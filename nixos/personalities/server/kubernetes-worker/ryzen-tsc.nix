# TSC workaround for the Ryzen workers (ASRock Rack X470D4U).
#
# At boot the kernel calibrates the TSC, then refines the result against the
# HPET or ACPI PM timer for about a second. On these boards the first value is
# right but the refined one is often ~0.08% high, which makes the clock drift or
# drops the node to a much slower clocksource. The cause is unknown.
#
# With neither timer available the kernel skips the refinement and keeps the
# first value; NTP corrects what is left. tsc=reliable is required because the
# clocksource watchdog then has no second clock to check the TSC against.
{
  boot.kernelParams = ["tsc=reliable" "hpet=disable" "pmtmr=0"];
}
