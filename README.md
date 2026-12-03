# Custom fan curves for the AMD Radeon AI PRO R9700

Targets SMU 14.0.2. amdgpu has no working userspace fan control on
this card, so this is a small kernel module that writes the fan curve
into the SMU, an apply script, and a systemd unit that runs the script
at boot. The curve is runtime only: it is gone after a reboot unless
the unit re-applies it, and nothing is written to the VBIOS.

The curve is `PWM_CURVE` in `/etc/default/r9700-fan`. Change that and
re-run the applier.

## Why a kernel module

amdgpu exposes nothing usable for fan control on this card:

- `pp_table` writes are accepted but ignored.
- Overdrive sysfs is not registered (the Pro SKU's `FeatureCtrlMask` is zero).
- There is no writable fan PWM.

The fan table in the SMU is reachable only through `smu_cmn_update_table`,
an internal kernel API that AMD has not exposed to userspace. So the
module does the table transfer itself and reads the table back to verify
each write.

## The SMU overdrive table

The fan curve lives in SMU table 11 (`SMU_TABLE_OVERDRIVE`): a 156-byte
`OverDriveTable_t` that the module transfers whole through
`smu_cmn_update_table` (driver→SMU to write, SMU→driver to read back).
The layout is the SMU 14.0 driver interface from the kernel source
(`pmfw_if/smu14_driver_if_v14_0.h`); every offset in the module was
checked against it:

| offset | field | type | use |
|--------|-------|------|-----|
| 0 | `FeatureCtrlMask` | u32 | bit 4 `FAN_CURVE` set, bit 5 `FAN_LEGACY` cleared; other bits (VF curve 0, PPT 3, clocks 8-10, …) preserved |
| 40 | `FanLinearPwmPoints[6]` | 6 × u8 | PWM % at the six breakpoints, 0-100 |
| 46 | `FanLinearTempPoints[6]` | 6 × u8 | breakpoint temperatures in °C |
| 52 | `FanMinimumPwm` | u16 | PWM floor; untouched |
| 54 | `AcousticTargetRpmThreshold` | u16 | acoustic mode; untouched |
| 56 | `AcousticLimitRpmThreshold` | u16 | acoustic mode; untouched |
| 58 | `FanTargetTemperature` | u16 | auto-mode target, 40-105 °C |
| 60 | `FanZeroRpmEnable` | u8 | zero-RPM mode; untouched |
| 61 | `FanZeroRpmStopTemp` | u8 | zero-RPM mode; untouched |
| 62 | `FanMode` | u8 | 0 = auto, 1 = manual linear (the curve) |

Offsets 4-39 hold voltage, clock, and power fields; the module reads the
whole table, patches the fan fields, and writes it back.

Behavior learned the hard way:

- The firmware takes one temperature grid: 40/55/65/75/85/100 °C. The
  module hardcodes it and the applier verifies it in the readback.
- The SMU can ack the upload with `-EIO` while still committing the
  table (seen under active power management). The module re-reads the
  table after every write and trusts the readback over the ack.
- `FanMode` matters as much as the curve: in mode 0 the SMU ignores the
  six points and runs auto mode against `FanTargetTemperature`.
- It is the same table Windows Adrenalin programs for its fan curves.

## Build and install

Build requires `build-essential` and `linux-headers-$(uname -r)`.
Tested on Ubuntu 26.04 (kernel 7.0.0-44-generic); other releases work
as long as the in-tree amdgpu driver supports this card's SMU 14.0.2.

```sh
cd module/fan-only
make -C /lib/modules/$(uname -r)/build M=$PWD modules
sudo install -d /usr/local/lib/r9700-fan
sudo install -m 755 r9700_fan.ko /usr/local/lib/r9700-fan/
sudo install -m 755 ../../contrib/r9700-fan-apply.sh /usr/local/sbin/r9700-fan-apply
sudo install -m 644 ../../contrib/r9700-fan.service /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable r9700-fan
```

## Configuration

`/etc/default/r9700-fan`, example:

```
CARD_BDF=0000:03:00.0
MODULE_PATH=/usr/local/lib/r9700-fan/r9700_fan.ko
TARGET_TEMP=80
PWM_CURVE=30,40,55,75,95,100
```

- `CARD_BDF`: the card to tune, full BDF form (`lspci -D`). Only this card gets the curve.
- `MODULE_PATH`: where `r9700_fan.ko` is installed.
- `TARGET_TEMP`: the target temperature stored in the table's auto-mode field; not used while the manual curve is active (40-105).
- `PWM_CURVE`: fan % at 40/55/65/75/85/100 °C hotspot. Six values, 0-100, non-decreasing.

The applier checks the format, not whether the curve will actually cool
the card. For sustained load, keep the hotspot under about 95 °C
(thermal shutdown is at 110 °C).

## Tuning

The temperature breakpoints (40/55/65/75/85/100 °C) are fixed in the
SMU; only the six PWM values and the target temperature are tunable.

Two module parameters work at runtime, no reload needed:

```sh
# Dump the table the firmware is actually running (goes to dmesg)
echo 1 | sudo tee /sys/module/r9700_fan/parameters/fan_inspect
dmesg | grep 'r9700_fan: OD table' | tail -1

# Change the auto-mode target (40-105)
echo 82 | sudo tee /sys/module/r9700_fan/parameters/target_temp_only
```

The curve itself is fixed at module load; a changed `PWM_CURVE` takes
effect the next time the applier runs (it reloads the module if the
loaded curve differs).

To port this to another card, the module's hardcoded OverDrive table
offsets (SMU 14.0.2) have to be re-derived for that card's SMU; a
different kernel just needs the rebuild above.

## Operation

Apply or re-apply the configured curve:

```sh
sudo /usr/local/sbin/r9700-fan-apply
```

It prints nothing to the terminal; everything goes to
`/var/log/r9700-fan-apply.log`. `SUCCESS` means the firmware readback
matched the requested curve. On failure the reason is in the log and in
`dmesg | grep r9700_fan`.

- The unit re-applies the curve at boot; check with `systemctl status r9700-fan`.
- Suspend/resume drops the curve; re-run the applier after resume.
- The module is tied to the kernel it was built for. After a kernel
  update, rebuild (build steps above) and re-run the applier; the
  applier refuses a vermagic mismatch, so until then the card runs the
  stock curve.
- To remove: `sudo systemctl disable r9700-fan`, then reboot.
- insmod failing with "Key was rejected by service" means Secure Boot is on.

MIT for the docs and scripts; the module is GPL-2.0.

Some code is adapted from
[arczewski/r9700-tune](https://github.com/arczewski/r9700-tune).
