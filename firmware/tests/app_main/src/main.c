/*
 * The app's main() (firmware/app/src/main.c, renamed mn_app_main here), run
 * on a thread: the LED blinks once a second; a LED that isn't ready, or
 * can't be configured (the open_drain.overlay scenario), ends it with 1.
 */
#include <zephyr/drivers/gpio.h>
#include <zephyr/drivers/gpio/gpio_emul.h>
#include <zephyr/kernel.h>
#include <zephyr/ztest.h>

int mn_app_main(void);

K_THREAD_STACK_DEFINE(app_stack, 4096);
static struct k_thread app_thread;
static int result;

static void run_app(void *a, void *b, void *c)
{
    ARG_UNUSED(a);
    ARG_UNUSED(b);
    ARG_UNUSED(c);
    result = mn_app_main();
}

/* Starts main(); returns once it has had `ms` to run. */
static void start_app(int ms)
{
    result = -1000; /* still running */
    k_thread_create(&app_thread, app_stack, K_THREAD_STACK_SIZEOF(app_stack), run_app, NULL, NULL,
                    NULL, K_PRIO_PREEMPT(5), 0, K_NO_WAIT);
    k_msleep(ms);
}

#if DT_GPIO_FLAGS(DT_ALIAS(led0), gpios) & GPIO_OPEN_DRAIN

ZTEST(app_main, test_led_that_cant_be_configured)
{
    start_app(100);
    zassert_equal(result, 1);
}

#else

static const struct gpio_dt_spec led = GPIO_DT_SPEC_GET(DT_ALIAS(led0), gpios);

ZTEST(app_main, test_blinks_once_a_second)
{
    start_app(50);
    const int first = gpio_emul_output_get(led.port, led.pin);

    k_msleep(1000);
    const int second = gpio_emul_output_get(led.port, led.pin);

    k_msleep(1000);
    const int third = gpio_emul_output_get(led.port, led.pin);

    zassert_equal(result, -1000, "main() keeps running");
    zassert_not_equal(first, second);
    zassert_equal(first, third);
    k_thread_abort(&app_thread);
}

ZTEST(app_main, test_led_not_ready)
{
    /* As if the GPIO driver had failed to start. */
    const uint8_t saved = led.port->state->init_res;

    led.port->state->init_res = 1;
    start_app(100);
    led.port->state->init_res = saved;
    zassert_equal(result, 1);
}

#endif

ZTEST_SUITE(app_main, NULL, NULL, NULL, NULL, NULL);
