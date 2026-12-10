#!/usr/bin/env python3
"""
Standalone ARM Cortex-M4F E2E verification harness using Unicorn Engine.

Executes the actual vendor STM32_Application-v2.0.0-gen2.2-main.bin binary against
erased STM32 flash slots (0x0800F800, 0x08040000, 0x08070000, 0x08078000), runs full
OTA updates over both BLE (USART1/flag=1) and USB-C (USART2/flag=0), simulates the
bootloader SHA-256 verification and staging->active copy on CMD04*, cold-boots the
flashed image, verifies version readbacks (CMD17*, CMD10*), exercises all four
clinical cartridge test profiles in STM32_Config_Chip + STM32_Config_Assay, tests
station-lock (CMD97* / CMD98* / MOD03* status-11 rejection), and checks error recovery
when config slots are missing or unconfigured.

Never touches any serial port or Bluetooth hardware.
"""
import glob
import hashlib
import os
import struct
import sys
import time
import zipfile

from unicorn import UC_ARCH_ARM, UC_HOOK_CODE, UC_MODE_MCLASS, UC_MODE_THUMB, Uc
from unicorn.arm_const import (
    UC_ARM_REG_C1_C0_2,
    UC_ARM_REG_LR,
    UC_ARM_REG_PC,
    UC_ARM_REG_R0,
    UC_ARM_REG_R1,
    UC_ARM_REG_R2,
    UC_ARM_REG_R3,
    UC_ARM_REG_SP,
    UC_CPU_ARM_CORTEX_M4,
)

FLASH_BASE = 0x08000000
FLASH_SIZE = 0x00080000
SRAM_BASE = 0x20000000
SRAM_SIZE = 0x00040000
STOP_ADDR = 0x0807FFFE

APP_SLOT_ADDR = 0x08010000
STAGING_SLOT_ADDR = 0x08040000
ASSAY_SLOT_ADDR = 0x08070000
CHIP_SLOT_ADDR = 0x08078000
BOOT_FLAG_ADDR = 0x0800F800


def load_payloads():
    """Load vendor binaries from ./payloads/*.bin or local app.ipa/metrix.ipa."""
    if os.path.isdir("payloads"):
        apps = sorted(glob.glob("payloads/STM32_Application-*.bin"))
        assays = sorted(glob.glob("payloads/STM32_Config_Assay-*.bin"))
        chips = sorted(glob.glob("payloads/STM32_Config_Chip-*.bin"))
        if apps and assays and chips:
            with open(apps[0], "rb") as f:
                app_bin = f.read()
            with open(assays[0], "rb") as f:
                assay_bin = f.read()
            with open(chips[0], "rb") as f:
                chip_bin = f.read()
            return app_bin, assay_bin, chip_bin

    for ipa_path in ("app.ipa", "metrix.ipa"):
        if os.path.isfile(ipa_path):
            with zipfile.ZipFile(ipa_path) as z:
                app_bin = z.read(
                    "Payload/MetrixReaderFirmwareUpdater.app/STM32_Application-v2.0.0-gen2.2-main.bin"
                )
                assay_bin = z.read(
                    "Payload/MetrixReaderFirmwareUpdater.app/STM32_Config_Assay-v2.0.0-gen2.2-main.bin"
                )
                chip_bin = z.read(
                    "Payload/MetrixReaderFirmwareUpdater.app/STM32_Config_Chip-v2.0.0-gen2.2-main.bin"
                )
                return app_bin, assay_bin, chip_bin

    raise FileNotFoundError(
        "No vendor payloads found in ./payloads/*.bin or app.ipa/metrix.ipa"
    )


class Stm32UnicornSim:
    """Emulates the STM32L4 MCU executing STM32_Application-v2.0.0-gen2.2-main.bin."""

    def __init__(self, initial_app: bytes):
        self.uc = Uc(UC_ARCH_ARM, UC_MODE_THUMB | UC_MODE_MCLASS)
        self.uc.ctl_set_cpu_model(UC_CPU_ARM_CORTEX_M4)
        self.uc.reg_write(UC_ARM_REG_C1_C0_2, 0x00F00000)

        self.uc.mem_map(FLASH_BASE, FLASH_SIZE)
        self.uc.mem_map(SRAM_BASE, SRAM_SIZE)
        self.uc.mem_map(0x40000000, 0x20000000)
        self.uc.mem_map(0xA0000000, 0x00100000)
        self.uc.mem_map(0xE0000000, 0x00100000)

        self.uc.mem_write(FLASH_BASE, b"\xff" * FLASH_SIZE)
        self.uc.mem_write(APP_SLOT_ADDR, initial_app)

        self.eeprom = bytearray(256)
        self._put_ee(0x00, "B2021226001746")
        self._put_ee(0x10, "LOT-PCBA-01")
        self._put_ee(0x20, "801-00009_RevA")
        self._put_ee(0x30, "R211123B001425")
        self._put_ee(0x40, "LOT-RDR-01")
        self._put_ee(0x50, "REF-RDR-01")
        self._put_ee(0x60, "Metrix Reader")
        self._put_ee(0x70, "Aptitude")
        self._put_ee(0x90, "2AC7Z-ESPS3")
        self._put_ee(0xA8, "v1.0.1")
        self._put_ee(0xB8, "822-00011")

        self.huart2_tx = []
        self.huart1_tx = []
        self.rx_stream = bytearray()
        self.rx_offset = 0
        self.reset_requested = False
        self.tick_ms = 1000
        self.virtual_sensor_pins = 0

        hook_addrs = [
            0x08028358, 0x08028484, 0x0801D8F8, 0x08023A74, 0x08023AB8, 0x080239C8,
            0x0801C44C, 0x0801DFA8, 0x080183F8, 0x0801843C, 0x08021E6C, 0x08021E78,
            0x080184E4, 0x080110A4, 0x08019310, 0x08016740, 0x080167CC, 0x08016844,
            0x080168E4, 0x08016A20, 0x08016A90, 0x08016AE0, 0x08016CD8, 0x08016D54,
            0x08019228, 0x0801A2C4, 0x08011060, 0x08018224, 0x0801C478, 0x0801C4AC,
            0x0801FCC8, 0x0801FD28, 0x0801FDAC, 0x0801FDE8, 0x08011730, 0x08012024,
            0x0801E790, 0x0801F378,
        ]
        for h in hook_addrs:
            self.uc.hook_add(UC_HOOK_CODE, self._on_code, begin=h, end=h)

    def _put_ee(self, off: int, s: str):
        self.eeprom[off : off + 16] = s.encode().ljust(16, b"\x00")

    def _ret(self, retval=None):
        if retval is not None:
            self.uc.reg_write(UC_ARM_REG_R0, retval)
        lr = self.uc.reg_read(UC_ARM_REG_LR)
        self.uc.reg_write(UC_ARM_REG_PC, lr | 1)

    def _on_code(self, uc, address, size, user_data):
        if address == 0x08028358:  # HAL_UART_Transmit
            huart = uc.reg_read(UC_ARM_REG_R0)
            buf_ptr = uc.reg_read(UC_ARM_REG_R1)
            length = uc.reg_read(UC_ARM_REG_R2)
            data = bytes(uc.mem_read(buf_ptr, length))
            if huart == 0x200064F4:
                self.huart2_tx.append(data)
            elif huart == 0x20006464:
                self.huart1_tx.append(data)
            self._ret(0)
        elif address == 0x08028484:  # HAL_UART_Receive (blocking 1B stream RX)
            buf_ptr = uc.reg_read(UC_ARM_REG_R1)
            length = uc.reg_read(UC_ARM_REG_R2)
            chunk = bytes(self.rx_stream[self.rx_offset : self.rx_offset + length])
            assert len(chunk) == length, (
                f"UART RX underflow at {self.rx_offset}/{len(self.rx_stream)}"
            )
            self.rx_offset += len(chunk)
            uc.mem_write(buf_ptr, chunk)
            self._ret(0)
        elif address == 0x0801D8F8:  # erase_flash_pages(start_page, num_pages)
            start_page = uc.reg_read(UC_ARM_REG_R0)
            num_pages = uc.reg_read(UC_ARM_REG_R1)
            uc.mem_write(FLASH_BASE + start_page * 2048, b"\xff" * (num_pages * 2048))
            self._ret(0)
        elif address in (0x08023A74, 0x08023AB8):  # HAL_FLASH_Unlock / Lock
            self._ret(0)
        elif address == 0x080239C8:  # HAL_FLASH_Program(Type, Addr, Lo32, Hi32)
            dst = uc.reg_read(UC_ARM_REG_R1)
            lo = uc.reg_read(UC_ARM_REG_R2)
            hi = uc.reg_read(UC_ARM_REG_R3)
            uc.mem_write(dst, struct.pack("<II", lo, hi))
            self._ret(0)
        elif address == 0x0801C44C:  # __NVIC_SystemReset
            self.reset_requested = True
            uc.emu_stop()
        elif address == 0x0801DFA8:  # Wait for cartridge removal after status=8
            uc.emu_stop()
        elif address == 0x080183F8:  # eeprom_read(buf, mem_addr, len)
            buf = uc.reg_read(UC_ARM_REG_R0)
            off = uc.reg_read(UC_ARM_REG_R1) & 0xFF
            ln = uc.reg_read(UC_ARM_REG_R2) & 0xFF
            uc.mem_write(buf, bytes(self.eeprom[off : off + ln]))
            self._ret(0)
        elif address == 0x0801843C:  # eeprom_write(buf, mem_addr, len)
            buf = uc.reg_read(UC_ARM_REG_R0)
            off = uc.reg_read(UC_ARM_REG_R1) & 0xFF
            ln = uc.reg_read(UC_ARM_REG_R2) & 0xFF
            self.eeprom[off : off + ln] = uc.mem_read(buf, ln)
            self._ret(0)
        elif address == 0x08021E6C:  # HAL_GetTick
            self.tick_ms += 10
            self._ret(self.tick_ms)
        elif address == 0x08021E78:  # HAL_Delay
            self.tick_ms += uc.reg_read(UC_ARM_REG_R0)
            self._ret(0)
        elif address == 0x08011730:  # get355Version
            uc.mem_write(uc.reg_read(UC_ARM_REG_R0), b"2.2.0\x00")
            self._ret(0)
        elif address == 0x08012024:  # readSensorPins
            self._ret(self.virtual_sensor_pins)
        elif address == 0x0801E790:  # runAssayStage
            stage_idx = uc.reg_read(UC_ARM_REG_R0)
            stage_cnt = uc.mem_read(0x20000C04 + 0x40, 1)[0]
            assert stage_idx < stage_cnt, f"stage_idx {stage_idx} >= {stage_cnt}"
            self._ret(0)
        elif address == 0x0801F378:  # callResults
            chip_name = bytes(uc.mem_read(0x2000158C, 32)).split(b"\x00")[0]
            assert len(chip_name) > 0, "Empty chip_name in loaded sensor config"
            self._ret(0)
        else:
            if address == 0x08016844:
                uc.mem_write(uc.reg_read(UC_ARM_REG_R0), struct.pack("<I", 4096))
                uc.mem_write(uc.reg_read(UC_ARM_REG_R1), struct.pack("<I", 1))
            self._ret(0)

    def call(self, addr: int, r0: int = 0, r1: int = 0):
        self.uc.reg_write(UC_ARM_REG_SP, 0x2001C000)
        self.uc.reg_write(UC_ARM_REG_R0, r0)
        self.uc.reg_write(UC_ARM_REG_R1, r1)
        self.uc.reg_write(UC_ARM_REG_LR, STOP_ADDR | 1)
        self.uc.emu_start(addr | 1, STOP_ADDR)

    def cold_boot(self):
        data_bytes = bytes(self.uc.mem_read(0x080391A8, 0x7C0))
        self.uc.mem_write(0x20000000, data_bytes)
        self.uc.mem_write(0x200007C0, b"\x00" * (0x6768 - 0x7C0))
        self.huart1_tx.clear()
        self.huart2_tx.clear()
        self.reset_requested = False
        self.call(0x0801DFEC)

    def reader_status(self) -> int:
        return self.uc.mem_read(0x2000607B, 1)[0]

    def debug_gate(self) -> int:
        return self.uc.mem_read(0x200005B4, 1)[0]

    def send_cmd(self, cmd: str, flag: int = 1, payload: bytes = b""):
        self.huart1_tx.clear()
        self.huart2_tx.clear()
        self.rx_stream = bytearray(payload)
        self.rx_offset = 0
        cmd_buf = 0x20006070 if flag == 1 else 0x20006064
        self.uc.mem_write(cmd_buf, cmd.encode() + b"\x00")
        self.call(0x0801C698, cmd_buf, flag)
        return b"".join(self.huart1_tx), b"".join(self.huart2_tx)

    def bootloader_apply_and_reboot(self):
        assert self.reset_requested, "CMD04* did not request NVIC reset"
        boot_flag = struct.unpack("<Q", self.uc.mem_read(BOOT_FLAG_ADDR, 8))[0]
        assert boot_flag == 1, f"Expected Page 31 boot flag=1, got {boot_flag}"
        staged = bytes(self.uc.mem_read(STAGING_SLOT_ADDR, len_staged := 196608))
        body_len = struct.unpack("<I", staged[0x2FFFC:0x30000])[0]
        assert hashlib.sha256(staged[:body_len]).digest() == staged[body_len : body_len + 32], (
            "Staging slot SHA-256 mismatch before bootloader copy"
        )
        self.uc.mem_write(APP_SLOT_ADDR, staged)
        self.uc.mem_write(BOOT_FLAG_ADDR, b"\xff" * 2048)
        self.cold_boot()

    def run_cartridge_cycle(self, sid: int):
        self.virtual_sensor_pins = sid
        for _ in range(3):
            self.call(0x08011ECC)
        st_insert = self.reader_status()
        self.huart2_tx.clear()
        self.call(0x0801E160)
        st_test = self.reader_status()
        log_out = b"".join(self.huart2_tx).decode(errors="replace")
        loaded_chip = bytes(self.uc.mem_read(0x2000158C, 32)).split(b"\x00")[0]
        loaded_assay = bytes(self.uc.mem_read(0x200015CC, 32)).split(b"\x00")[0]
        stage_cnt = self.uc.mem_read(0x20000C04 + 0x40, 1)[0]
        self.virtual_sensor_pins = 0
        for _ in range(3):
            self.call(0x08011ECC)
        st_removed = self.reader_status()
        return st_insert, st_test, st_removed, loaded_chip, loaded_assay, stage_cnt, log_out


def verify_update_and_clinical_tests(mode_name: str, flag: int, app_bin: bytes, assay_bin: bytes, chip_bin: bytes):
    sim = Stm32UnicornSim(app_bin)
    sim.cold_boot()
    assert sim.reader_status() == 4
    assert sim.debug_gate() == 0, "Expected huart2 debug gate=0 on cold boot"
    assert bytes(sim.eeprom[0xA8:0xAE]) == b"v2.0.0"

    if flag == 0:
        # Prove huart2 ignores CMD17* before MOD03*, then unlocks on MOD03*
        _, usb_ignored = sim.send_cmd("CMD17", flag=0)
        assert usb_ignored == b"", f"Expected huart2 silent before MOD03*, got {usb_ignored!r}"
        _, usb_mod = sim.send_cmd("MOD03", flag=0)
        assert b"Current Mode: debug" in usb_mod
        assert sim.debug_gate() == 1

    ble1, usb1 = sim.send_cmd("CMD01", flag=flag, payload=chip_bin)
    assert bytes(sim.uc.mem_read(CHIP_SLOT_ADDR, 32768)) == chip_bin
    ble2, usb2 = sim.send_cmd("CMD02", flag=flag, payload=assay_bin)
    assert bytes(sim.uc.mem_read(ASSAY_SLOT_ADDR, 32768)) == assay_bin
    ble3, usb3 = sim.send_cmd("CMD03", flag=flag, payload=app_bin)
    assert bytes(sim.uc.mem_read(STAGING_SLOT_ADDR, 196608)) == app_bin

    if flag == 1:
        assert ble1 == b"ACK05ACK01"
        assert ble2 == b"ACK05ACK01"
        assert ble3 == b"ACK05ACK01"
    else:
        assert b"Please send chip selection configuration file" in usb1 and b"updated successfully!" in usb1
        assert b"Please send assay manager configuration file" in usb2 and b"updated successfully!" in usb2
        assert b"Please send new firmware file" in usb3 and b"Boot info updated successfully!" in usb3

    ble4, _ = sim.send_cmd("CMD04", flag=flag)
    if flag == 1:
        assert ble4 == b"ACK01"
    sim.bootloader_apply_and_reboot()
    assert sim.reader_status() == 4
    assert sim.debug_gate() == 0

    # Enable huart2 debug output cleanly after reboot so clinical test logs can be inspected
    _, usb_mod = sim.send_cmd("MOD03", flag=0)
    assert b"Current Mode: debug" in usb_mod
    ble_ver, _ = sim.send_cmd("CMD17", flag=1)
    assert b"^R211123B001425/v2.0.0/2.2.0/v2.0.0-gen2.2/v2.0.0-gen2.2/822-00011^" in ble_ver
    _, usb_ver = sim.send_cmd("CMD17", flag=0)
    assert b"^R211123B001425/v2.0.0/2.2.0/v2.0.0-gen2.2/v2.0.0-gen2.2/822-00011^" in usb_ver
    _, usb_meta = sim.send_cmd("CMD10", flag=0)
    assert b"Device meta data report done!" in usb_meta

    # Exercise all 4 shipped clinical cartridge profiles
    for sid, exp_chip, exp_assay, exp_stages in [
        (1, b"COVID FLU",  b"bs1-2heater_4stage", 4),
        (3, b"DEMO",       b"bs3-2heater_1stage", 1),
        (6, b"COVID 510K", b"bs6-2heater_4stage", 4),
        (7, b"COVID",      b"bs7-2heater_4stage", 4),
    ]:
        st_ins, st_tst, st_rem, chip, assay, sc, log_out = sim.run_cartridge_cycle(sid)
        assert st_ins == 3, f"{mode_name} sid={sid}: insert status={st_ins}"
        assert st_tst == 8, f"{mode_name} sid={sid}: test status={st_tst}"
        assert st_rem == 4, f"{mode_name} sid={sid}: post-remove status={st_rem}"
        assert chip == exp_chip and assay == exp_assay and sc == exp_stages
        assert "Sensor configuration and assay manager successfully loaded" in log_out
        assert "Result calling finished" in log_out
        assert "Testing finished" in log_out

    # Verify CMD97* station-lock blocks clinical test AND rejects MOD03* with ACK03 until CMD98*
    ble_lock, _ = sim.send_cmd("CMD97", flag=1)
    assert ble_lock == b"ACK01" and sim.reader_status() == 11
    ble_mod_err, usb_mod_err = sim.send_cmd("MOD03", flag=1)
    assert ble_mod_err == b"ACK03" and b"Cannot switch mode now. Current status: 11, required status: 4" in usb_mod_err

    sim.virtual_sensor_pins = 1
    for _ in range(3):
        sim.call(0x08011ECC)
    assert sim.reader_status() == 11
    sim.call(0x0801E160)
    assert sim.reader_status() == 11

    ble_unlock, _ = sim.send_cmd("CMD98", flag=1)
    assert ble_unlock == b"ACK01" and sim.reader_status() == 3
    sim.huart2_tx.clear()
    sim.call(0x0801E160)
    assert sim.reader_status() == 8
    assert "Testing finished" in b"".join(sim.huart2_tx).decode(errors="replace")
    sim.virtual_sensor_pins = 0
    for _ in range(3):
        sim.call(0x08011ECC)
    assert sim.reader_status() == 4

    # Negative check: unrecognized/corrupt sensor slot enters error state 7 & clears on cartridge removal
    st_ins, st_tst, st_rem, _, _, _, bad_log = sim.run_cartridge_cycle(2)
    assert st_ins == 3 and st_tst == 7 and st_rem == 4
    assert "Error: Sensor is not recognized" in bad_log
    print(f"[PASS] {mode_name} full flash + reboot + version verify + 4 clinical tests + lock/error recovery")


def main():
    t0 = time.time()
    app_bin, assay_bin, chip_bin = load_payloads()
    verify_update_and_clinical_tests("BLE (USART1 flag=1)", 1, app_bin, assay_bin, chip_bin)
    verify_update_and_clinical_tests("USB-C (USART2 flag=0)", 0, app_bin, assay_bin, chip_bin)
    print(f"ALL UNICORN E2E FLASH + REBOOT + 4 CLINICAL CARTRIDGE TESTS PASSED ({time.time() - t0:.2f}s)")


if __name__ == "__main__":
    main()
