#include "asr/whisper_engine.hpp"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <string>
#include <thread>
#include <vector>

#include <ggml-backend.h>
#include <whisper.h>

namespace micnote::asr {

namespace {

// whisper.cpp logs to stderr by default; the CLI and app have their own.
void Quiet(enum ggml_log_level /*level*/, const char * /*text*/, void * /*user_data*/) {}

struct GpuDevice {
  std::string backend;  // "metal", "vulkan", "cuda", ...
};

// ggml's GPU devices, in the order whisper numbers them for gpu_device.
std::vector<GpuDevice> GpuDevices() {
  ggml_log_set(Quiet, nullptr);  // listing devices starts the backends, which log
  std::vector<GpuDevice> out;
  for (std::size_t i = 0; i < ggml_backend_dev_count(); ++i) {
    ggml_backend_dev_t dev = ggml_backend_dev_get(i);
    const auto type = ggml_backend_dev_type(dev);
    // GCOVR_EXCL_START: needs a GPU, which the coverage job hasn't (the asr
    // job's Vulkan and Metal builds run this).
    if (type != GGML_BACKEND_DEVICE_TYPE_GPU && type != GGML_BACKEND_DEVICE_TYPE_IGPU) {
      continue;
    }
    std::string backend = ggml_backend_reg_name(ggml_backend_dev_backend_reg(dev));
    std::ranges::transform(backend, backend.begin(),
                           [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    out.push_back(GpuDevice{.backend = std::move(backend)});
  }
  // GCOVR_EXCL_STOP
  return out;
}  // GCOVR_EXCL_LINE: gcc's exception cleanup of `out`

}  // namespace

std::vector<std::string> WhisperEngine::Backends() {
  std::vector<std::string> out = {"cpu"};
  for (const GpuDevice &d : GpuDevices()) {  // GCOVR_EXCL_BR_LINE: a GPU's
    // GCOVR_EXCL_START: a GPU's (see GpuDevices)
    if (std::ranges::find(out, d.backend) == out.end()) {
      out.push_back(d.backend);
    }
    // GCOVR_EXCL_STOP
  }
  return out;
}  // GCOVR_EXCL_LINE: gcc's exception cleanup of `out`

std::expected<std::unique_ptr<WhisperEngine>, AsrError> WhisperEngine::Load(
    const std::filesystem::path &model, const std::filesystem::path &vad_model,
    std::string_view backend) {
  whisper_log_set(Quiet, nullptr);
  whisper_context_params cparams = whisper_context_default_params();
  // whisper counts the GPU devices in ggml's order, as GpuDevices() does.
  std::string chosen = "cpu";
  const auto gpus = GpuDevices();
  if (backend == "cpu") {
    cparams.use_gpu = false;
  } else if (backend == "auto") {
    cparams.use_gpu = !gpus.empty();
    // GCOVR_EXCL_START: a GPU's (see GpuDevices)
    if (!gpus.empty()) {
      chosen = gpus.front().backend;
      cparams.gpu_device = 0;
    }
    // GCOVR_EXCL_STOP
  } else {
    const auto it = std::ranges::find(gpus, backend, &GpuDevice::backend);
    if (it == gpus.end()) {  // GCOVR_EXCL_BR_LINE: found only with a GPU
      return std::unexpected(AsrError::kBackend);
    }
    // GCOVR_EXCL_START: a GPU's (see GpuDevices)
    cparams.use_gpu = true;
    cparams.gpu_device = static_cast<int>(it - gpus.begin());
    chosen = it->backend;
    // GCOVR_EXCL_STOP
  }
  // whisper_full() loads the VAD model itself, on first use; loading it once
  // here too turns a bad path into kModel now rather than kFailed mid-job.
  if (!vad_model.empty()) {
    whisper_vad_context *vctx = whisper_vad_init_from_file_with_params(
        vad_model.string().c_str(), whisper_vad_default_context_params());
    if (vctx == nullptr) {
      return std::unexpected(AsrError::kModel);
    }
    whisper_vad_free(vctx);
  }
  whisper_context *ctx = whisper_init_from_file_with_params(model.string().c_str(), cparams);
  if (ctx == nullptr) {
    return std::unexpected(AsrError::kModel);
  }
  return std::unique_ptr<WhisperEngine>(
      new WhisperEngine(ctx, model.stem().string(), vad_model.string(),
                        std::move(chosen)));  // GCOVR_EXCL_BR_LINE: cleanup
}

WhisperEngine::~WhisperEngine() { whisper_free(ctx_); }

std::expected<std::vector<AsrSegment>, AsrError> WhisperEngine::Run(std::span<const float> pcm,
                                                                    const AsrOptions &options) {
  const bool beam = options.beam_size > 1;
  whisper_full_params p =
      whisper_full_default_params(beam ? WHISPER_SAMPLING_BEAM_SEARCH : WHISPER_SAMPLING_GREEDY);
  if (beam) {
    p.beam_search.beam_size = options.beam_size;
  }
  p.n_threads = options.threads > 0
                    ? options.threads
                    : static_cast<int>(std::clamp(std::thread::hardware_concurrency(), 1U, 8U));
  p.language = options.language.c_str();
  p.detect_language = options.language == "auto";
  p.initial_prompt = options.initial_prompt.empty() ? nullptr : options.initial_prompt.c_str();
  p.token_timestamps = true;
  p.print_progress = false;
  p.print_realtime = false;
  p.print_timestamps = false;
  p.print_special = false;
  if (Vad()) {
    p.vad = true;
    p.vad_model_path = vad_model_.c_str();
    p.vad_params = whisper_vad_default_params();
  }

  std::vector<AsrSegment> out;
  if (pcm.empty()) {
    return out;
  }
  // whisper_full fails only when it can't allocate, which a test can't
  // arrange.
  if (whisper_full(ctx_, p, pcm.data(), static_cast<int>(pcm.size())) != 0) {  // GCOVR_EXCL_BR_LINE
    return std::unexpected(AsrError::kFailed);                                 // GCOVR_EXCL_LINE
  }
  const int n = whisper_full_n_segments(ctx_);
  for (int i = 0; i < n; ++i) {
    double logp = 0;
    const int tokens = whisper_full_n_tokens(ctx_, i);
    for (int t = 0; t < tokens; ++t) {
      logp += static_cast<double>(std::log(std::max(whisper_full_get_token_p(ctx_, i, t), 1e-9F)));
    }
    std::string text = whisper_full_get_segment_text(ctx_, i);
    // whisper puts a leading space on each segment.
    text.erase(0, text.find_first_not_of(' '));
    // t0/t1 are in 10 ms units.
    // GCOVR_EXCL_BR_START: cleanup; and whisper gives no segment without
    // tokens, so avg_logprob's 0 is only a guard.
    out.push_back(AsrSegment{
        .start_ms = whisper_full_get_segment_t0(ctx_, i) * 10,
        .end_ms = whisper_full_get_segment_t1(ctx_, i) * 10,
        .text = std::move(text),
        .avg_logprob = tokens > 0 ? logp / tokens : 0,
        .no_speech_prob = static_cast<double>(whisper_full_get_segment_no_speech_prob(ctx_, i))});
    // GCOVR_EXCL_BR_STOP
  }
  return out;
}

}  // namespace micnote::asr
