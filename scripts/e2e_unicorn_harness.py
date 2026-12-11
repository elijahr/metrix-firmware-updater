#!/usr/bin/env python3
"""
Standalone ARM Cortex-M4F E2E verification harness & local HTTP bridge using Unicorn Engine.

Executes the actual vendor STM32_Application-v2.0.0-gen2.2-main.bin binary against
erased STM32 flash slots (0x0800F800, 0x08040000, 0x08070000, 0x08078000), runs full
OTA updates over both BLE (USART1/flag=1) and USB-C (USART2/flag=0), simulates the
bootloader SHA-256 verification and staging->active copy on CMD04*, cold-boots the
flashed image, verifies version readbacks (CMD17*, CMD10*), exercises the un-stubbed
runAssayStage (0x0801E790), SWV peak finder (0x0801507C), callResults (0x0801F378),
and 3-LED PWM timer driver (0x0801A2C4 / 0x0801C32C) across all cartridge profiles and
failure modes, and optionally serves `--serve [PORT]` for the live browser Virtual GUI.

Never touches any serial port or Bluetooth hardware.
"""
import argparse
import base64
import glob
import hashlib
import json
import math
import os
import re
import struct
import sys
import threading
import time
import zipfile
from http.server import BaseHTTPRequestHandler, HTTPServer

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
        self.initial_app = initial_app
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
        self._put_ee(0x00, "B0000000001234")
        self._put_ee(0x10, "LOT-PCBA-01")
        self._put_ee(0x20, "801-00009_RevA")
        self._put_ee(0x30, "R000000B001234")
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

        # Clinical & hardware sensor simulation controls
        self.current_ch = 0
        self.positive_channels = {3}
        self.channel_drop_idx = {0: 22.0, 1: 22.0, 2: 22.0, 3: 22.0}
        self.fluidic_fill_ok = True
        self.heater_ok = True
        self.peak_in_range = True
        self.aducm355_ok = True
        self.latest_swv = {}
        self.last_test_log = ""
        self.flashed_app_override = None
        self.ble_mode = True
        self.esp_version = "v1.0.6"
        self.esp_slot_len = 0
        self.fault_reason = None

        hook_addrs = [
            0x00000000,
            0x08028358, 0x08028484, 0x0801D8F8, 0x08023A74, 0x08023AB8, 0x080239C8,
            0x0801C44C, 0x0801DFA8, 0x080183F8, 0x0801843C, 0x08021E6C, 0x08021E78,
            0x080184E4, 0x080110A4, 0x08019310, 0x08016740, 0x080167CC, 0x08016844,
            0x080168E4, 0x08016A20, 0x08016A90, 0x08016AE0, 0x08016CD8, 0x08016D54,
            0x08019228, 0x08011060, 0x08018224, 0x0801C478, 0x0801C4AC,
            0x0801FCC8, 0x0801FD28, 0x0801FDAC, 0x0801FDE8, 0x08011730, 0x08012024,
            # Un-stubbed clinical assay + peak + callResults + LEDs require hooking only lower HALs:
            0x080110F8, 0x08011264, 0x080112EC, 0x080114F4, 0x0801DE78,
            0x08016B58, 0x08017AD8, 0x0801EB7A, 0x0801E9B8,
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
        if address == 0x00000000:
            lr = uc.reg_read(UC_ARM_REG_LR)
            self.fault_reason = f"Jumped to 0x00000000 (LR=0x{lr:08x}; invalid config/stage)"
            uc.emu_stop()
            return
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
        elif address == 0x080110F8:  # send355ScanCmd(cfg, ch, hdr_out)
            self.current_ch = uc.reg_read(UC_ARM_REG_R1) & 0xFF
            return  # Execute natively to log JSON command
        elif address == 0x08011264:  # wait355ScanDone(timeout)
            self._ret(1 if self.aducm355_ok else 0)
        elif address == 0x080114F4:  # clear355RxBuf()
            self._ret(0)
        elif address == 0x080112EC:  # read355ScanData(float_buf, count_ptr)
            buf_ptr = uc.reg_read(UC_ARM_REG_R0)
            cnt_ptr = uc.reg_read(UC_ARM_REG_R1)
            ch = self.current_ch
            idx = uc.mem_read(0x200058D0 + ch, 1)[0]
            cur_stage = uc.mem_read(0x20006084, 1)[0]
            method = uc.mem_read(0x20000C04 + 0x44 + cur_stage * 192 + 0x24, 1)[0]
            if method == 2:
                val = 0.12 if self.fluidic_fill_ok else 0.01
                uc.mem_write(buf_ptr, struct.pack("<13f", *([val] * 13)))
                uc.mem_write(cnt_ptr, bytes([13]))
            else:
                if not self.peak_in_range:
                    peak_h = 180.0
                elif cur_stage == 3 and ch in self.positive_channels:
                    drop_idx = self.channel_drop_idx.get(ch, 22.0)
                    peak_h = 15.0 + 35.0 / (1.0 + math.exp((idx - drop_idx) / 2.5))
                else:
                    peak_h = 50.0
                pts = [
                    2.0 + 0.01 * i + peak_h * math.exp(-((i - 60.0) / 10.0) ** 2)
                    for i in range(121)
                ]
                self.latest_swv[ch] = pts
                uc.mem_write(buf_ptr, struct.pack("<121f", *pts))
                uc.mem_write(cnt_ptr, bytes([121]))
            self._ret(0)
        elif address in (0x0801EB7A, 0x0801E9B8):  # Stage wait interval check
            uc.mem_write(0x2000617C, struct.pack("<I", 5000))
            self.tick_ms += 20000
            return
        elif address == 0x0801DE78:  # Update simulated 3-zone heater temps before status emit
            t_left = struct.unpack("<f", uc.mem_read(0x20005BA0, 4))[0]
            t_right = struct.unpack("<f", uc.mem_read(0x20005BA4, 4))[0]
            t_top = struct.unpack("<f", uc.mem_read(0x20005BA8, 4))[0]
            if self.heater_ok:
                uc.mem_write(0x20005B88, struct.pack("<f", t_left if t_left < 150.0 else 25.0))
                uc.mem_write(0x20005B8C, struct.pack("<f", t_right if t_right < 150.0 else 25.0))
                uc.mem_write(0x20005B90, struct.pack("<f", t_top if t_top < 150.0 else 25.0))
                uc.mem_write(0x20005C22, b"\x01")
            else:
                uc.mem_write(0x20005B88, struct.pack("<f", 25.0))
                uc.mem_write(0x20005B8C, struct.pack("<f", 25.0))
                uc.mem_write(0x20005B90, struct.pack("<f", 25.0))
                uc.mem_write(0x20005C22, b"\x00")
            return
        elif address in (0x08016B58, 0x08017AD8):  # External QSPI flash log stubs
            self._ret(0)
        else:
            if address == 0x08016844:
                uc.mem_write(uc.reg_read(UC_ARM_REG_R0), struct.pack("<I", 4096))
                uc.mem_write(uc.reg_read(UC_ARM_REG_R1), struct.pack("<I", 1))
            self._ret(0)

    def call(self, addr: int, r0: int = 0, r1: int = 0):
        self.fault_reason = None
        self.uc.reg_write(UC_ARM_REG_SP, 0x2001C000)
        self.uc.reg_write(UC_ARM_REG_R0, r0)
        self.uc.reg_write(UC_ARM_REG_R1, r1)
        self.uc.reg_write(UC_ARM_REG_LR, STOP_ADDR | 1)
        self.uc.emu_start(addr | 1, STOP_ADDR, timeout=8_000_000)
        if self.fault_reason:
            raise RuntimeError(self.fault_reason)
        pc = self.uc.reg_read(UC_ARM_REG_PC) & ~1
        if pc != STOP_ADDR and not self.reset_requested and self.reader_status() != 8:
            # Allow __assert / normal early stops, fail cleanly only on true timeout
            if addr == 0x0801E160 and pc not in (STOP_ADDR, 0x0801DFA8):
                raise RuntimeError(f"Unicorn execution stopped early at PC=0x{pc:08x}")

    def cold_boot(self):
        data_bytes = bytes(self.uc.mem_read(0x080391A8, 0x7C0))
        self.uc.mem_write(0x20000000, data_bytes)
        self.uc.mem_write(0x200007C0, b"\x00" * (0x6768 - 0x7C0))
        self.huart1_tx.clear()
        self.huart2_tx.clear()
        self.reset_requested = False
        self.call(0x0801DFEC)
        self.tick_leds(1)

    def reader_status(self) -> int:
        return self.uc.mem_read(0x2000607B, 1)[0]

    def debug_gate(self) -> int:
        return self.uc.mem_read(0x200005B4, 1)[0]

    def read_leds_rgb(self):
        def u32(a):
            return struct.unpack("<I", self.uc.mem_read(a, 4))[0]
        return [
            [u32(0x40013434), u32(0x40000838), u32(0x40000834)],  # LED 0 Left
            [u32(0x40015034), u32(0x40000438), u32(0x40000434)],  # LED 1 Center
            [u32(0x40012C3C), u32(0x40012C38), u32(0x40012C34)],  # LED 2 Right
        ]

    def tick_leds(self, n: int = 1):
        for _ in range(n):
            self.call(0x0801C32C)
        return self.read_leds_rgb()

    def send_cmd(self, cmd: str, flag: int = 1, payload: bytes = b""):
        self.huart1_tx.clear()
        self.huart2_tx.clear()
        self.rx_stream = bytearray(payload)
        self.rx_offset = 0
        cmd_buf = 0x20006070 if flag == 1 else 0x20006064
        self.uc.mem_write(cmd_buf, cmd.encode() + b"\x00")
        self.call(0x0801C698, cmd_buf, flag)
        self.tick_leds(1)
        return b"".join(self.huart1_tx), b"".join(self.huart2_tx)

    def bootloader_apply_and_reboot(self):
        assert self.reset_requested, "CMD04* did not request NVIC reset"
        boot_flag = struct.unpack("<Q", self.uc.mem_read(BOOT_FLAG_ADDR, 8))[0]
        assert boot_flag == 1, f"Expected Page 31 boot flag=1, got {boot_flag}"
        staged = bytes(self.uc.mem_read(STAGING_SLOT_ADDR, 196608))
        body_len = struct.unpack("<I", staged[0x2FFFC:0x30000])[0]
        assert hashlib.sha256(staged[:body_len]).digest() == staged[body_len : body_len + 32], (
            "Staging slot SHA-256 mismatch before bootloader copy"
        )
        # Only overwrite executable code at 0x08010000 if staged contains real instructions
        if staged[0xDFEC:0xDFFC] != b"\x00" * 16:
            self.uc.mem_write(APP_SLOT_ADDR, staged)
            self.flashed_app_override = None
        else:
            # Keep real ARM instructions mapped so synthetic payloads can still test post-reboot runs
            self.flashed_app_override = staged
        self.uc.mem_write(BOOT_FLAG_ADDR, b"\xff" * 2048)
        self.cold_boot()

    def run_cartridge_cycle(self, sid: int, remove_after: bool = True):
        self.latest_swv = {}
        self.virtual_sensor_pins = sid
        for _ in range(3):
            self.call(0x08011ECC)
        st_insert = self.reader_status()
        self.huart2_tx.clear()
        self.call(0x0801E160)
        st_test = self.reader_status()
        self.tick_leds(1)
        log_out = b"".join(self.huart2_tx).decode(errors="replace")
        self.last_test_log = log_out
        loaded_chip = bytes(self.uc.mem_read(0x2000158C, 32)).split(b"\x00")[0]
        loaded_assay = bytes(self.uc.mem_read(0x200015CC, 32)).split(b"\x00")[0]
        stage_cnt = self.uc.mem_read(0x20000C04 + 0x40, 1)[0]
        st_removed = st_test
        if remove_after:
            self.virtual_sensor_pins = 0
            for _ in range(3):
                self.call(0x08011ECC)
            st_removed = self.reader_status()
            self.tick_leds(1)
        return st_insert, st_test, st_removed, loaded_chip, loaded_assay, stage_cnt, log_out

    def _read_ascii(self, addr: int, max_len: int = 32) -> str:
        raw = bytes(self.uc.mem_read(addr, max_len))
        if raw[0] in (0, 0xFF):
            return ""
        return raw.split(b"\x00")[0].split(b"\xff")[0].decode(errors="replace")

    def _slot_populated_bytes(self, addr: int, size: int) -> int:
        buf = bytes(self.uc.mem_read(addr, size))
        # Count non-erased bytes from start (approximate last non-0xFF word)
        for i in range(size - 1, -1, -1):
            if buf[i] != 0xFF:
                return i + 1
        return 0

    def get_state_dict(self) -> dict:
        boot_flag = struct.unpack("<Q", self.uc.mem_read(BOOT_FLAG_ADDR, 8))[0]
        res_mask = self.uc.mem_read(0x2000607D, 1)[0]
        ic_ch = self.uc.mem_read(0x20005C59, 1)[0]
        loaded_chip = self._read_ascii(0x2000158C, 32)
        loaded_assay = self._read_ascii(0x200015CC, 32)
        stage_cnt = self.uc.mem_read(0x20000C04 + 0x40, 1)[0]
        stage_idx = self.uc.mem_read(0x20006084, 1)[0]
        cur_stage = (
            self._read_ascii(0x20000C04 + 0x44 + stage_idx * 192, 32)
            if (self.virtual_sensor_pins != 0 and stage_cnt > 0 and stage_idx < stage_cnt)
            else ""
        )

        def u32f(a):
            v = struct.unpack("<f", self.uc.mem_read(a, 4))[0]
            return 0.0 if (math.isnan(v) or math.isinf(v)) else round(v, 2)

        ch_list = []
        pr_map = {}
        for m in re.finditer(
            r"Channel (\d+) data:.*?PR:\s*([\d.-]+),\s*CT:\s*([\d.-]+),\s*SD:\s*([\d.-]+)\s*(.*?)(?=Channel \d+ data:|Result calling)",
            self.last_test_log,
            re.S,
        ):
            idx_m = int(m.group(1))
            pr_map[idx_m] = (
                float(m.group(2)),
                float(m.group(3)),
                float(m.group(4)),
                "is positive" in m.group(5),
            )

        for ch in range(4):
            ch_off = 0x2000158C + 0xC4 + ch * 72
            en = self.uc.mem_read(ch_off, 1)[0]
            ch_name = self._read_ascii(ch_off + 2, 30) or f"ch{ch}"
            cnt = self.uc.mem_read(0x200058D0 + ch, 1)[0]
            cnt = min(cnt, 250)
            currents = list(struct.unpack(f"<{cnt}f", self.uc.mem_read(0x200018D0 + ch * 1024, cnt * 4))) if cnt > 0 else []
            times = list(struct.unpack(f"<{cnt}f", self.uc.mem_read(0x200038D0 + ch * 1024, cnt * 4))) if cnt > 0 else []
            swv_c = self.latest_swv.get(ch, [])
            swv_v = [-500.0 + 5.0 * i for i in range(len(swv_c))]
            pr, ct, sd, pos = pr_map.get(ch, (0.0, 0.0, 0.0, bool((res_mask >> ch) & 1)))
            ch_list.append({
                "channel": ch,
                "name": ch_name,
                "enabled": en != 0,
                "times": [round(t, 3) for t in times],
                "peak_currents": [round(c, 4) for c in currents],
                "swv_voltages": swv_v,
                "swv_currents": [round(x, 4) for x in swv_c],
                "pr": pr,
                "ct": ct,
                "sd": sd,
                "positive": pos,
            })

        return {
            "backend": "unicorn",
            "ble_mode": self.ble_mode,
            "reader_status": self.reader_status(),
            "sensor_id": self.virtual_sensor_pins,
            "debug_gate": self.debug_gate(),
            "locked": self.reader_status() == 11,
            "result_bitmask": res_mask,
            "ic_channel": ic_ch,
            "loaded_chip": loaded_chip,
            "loaded_assay": loaded_assay,
            "current_stage": cur_stage,
            "leds": self.read_leds_rgb(),
            "heaters": {
                "left": u32f(0x20005B88),
                "right": u32f(0x20005B8C),
                "top": u32f(0x20005B90),
                "left_target": u32f(0x20005BA0),
                "right_target": u32f(0x20005BA4),
                "top_target": u32f(0x20005BA8),
                "on_target": self.uc.mem_read(0x20005C22, 1)[0] != 0,
            },
            "versions": {
                "reader_sn": self.eeprom[0x30:0x40].split(b"\x00")[0].decode(errors="replace"),
                "mcu": self.eeprom[0xA8:0xB8].split(b"\x00")[0].decode(errors="replace"),
                "aducm355": "2.2.0",
                "chip_config": self._read_ascii(CHIP_SLOT_ADDR + 0x700, 32),
                "assay_manager": self._read_ascii(ASSAY_SLOT_ADDR + 0x0041, 32),
                "esp32": self.esp_version,
            },
            "flash": {
                "boot_flag_p31": 0 if boot_flag == 0xFFFFFFFFFFFFFFFF else boot_flag,
                "active_app_bytes": len(self.flashed_app_override) if self.flashed_app_override else self._slot_populated_bytes(APP_SLOT_ADDR, 196608),
                "staging_app_bytes": self._slot_populated_bytes(STAGING_SLOT_ADDR, 196608),
                "assay_cfg_bytes": self._slot_populated_bytes(ASSAY_SLOT_ADDR, 32768),
                "chip_cfg_bytes": self._slot_populated_bytes(CHIP_SLOT_ADDR, 32768),
                "esp_ota_bytes": self.esp_slot_len,
            },
            "channels": ch_list,
        }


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

    _, usb_mod = sim.send_cmd("MOD03", flag=0)
    assert b"Current Mode: debug" in usb_mod
    ble_ver, _ = sim.send_cmd("CMD17", flag=1)
    assert b"^R000000B001234/v2.0.0/2.2.0/v2.0.0-gen2.2/v2.0.0-gen2.2/822-00011^" in ble_ver
    _, usb_ver = sim.send_cmd("CMD17", flag=0)
    assert b"^R000000B001234/v2.0.0/2.2.0/v2.0.0-gen2.2/v2.0.0-gen2.2/822-00011^" in usb_ver
    _, usb_meta = sim.send_cmd("CMD10", flag=0)
    assert b"Device meta data report done!" in usb_meta

    # Exercise all 4 shipped clinical cartridge profiles using un-stubbed ARM stages + peak find + callResults.
    # Note: sid=3 (DEMO) has only Stage 0 (ch_mask=0x00, no SWV scans), so real callResults reports status=6.
    sim.positive_channels = {0, 3}
    for sid, exp_chip, exp_assay, exp_stages, exp_status in [
        (1, b"COVID FLU",  b"bs1-2heater_4stage", 4, 8),
        (3, b"DEMO",       b"bs3-2heater_1stage", 1, 6),
        (6, b"COVID 510K", b"bs6-2heater_4stage", 4, 8),
        (7, b"COVID",      b"bs7-2heater_4stage", 4, 8),
    ]:
        st_ins, st_tst, st_rem, chip, assay, sc, log_out = sim.run_cartridge_cycle(sid)
        assert st_ins == 3, f"{mode_name} sid={sid}: insert status={st_ins}"
        assert st_tst == exp_status, f"{mode_name} sid={sid}: test status={st_tst} != {exp_status}"
        assert st_rem == 4, f"{mode_name} sid={sid}: post-remove status={st_rem}"
        assert chip == exp_chip and assay == exp_assay and sc == exp_stages
        assert "Sensor configuration and assay manager successfully loaded" in log_out
        if exp_status == 8:
            assert "Result calling finished" in log_out
        assert "Testing finished" in log_out

    # Verify distinct clinical result bitmasks & real TIM CCR LED hardware outputs on COVID FLU (sid=1)
    for pos_chs, exp_mask, exp_leds in [
        ({3},    0x08, [[0, 1000, 0], [0, 0, 0], [0, 0, 0]]),         # Negative -> Green on LED 0
        ({0, 3}, 0x09, [[0, 0, 0], [0, 0, 0], [1000, 0, 0]]),         # COVID+ -> Red on LED 2
        ({1, 3}, 0x0A, [[0, 0, 0], [0, 0, 0], [0, 0, 750]]),          # Flu A+ -> Blue on LED 2
        ({2, 3}, 0x0C, [[0, 0, 0], [0, 0, 0], [1000, 500, 0]]),       # Flu B+ -> Orange on LED 2
        (set(),  0x00, [[1000, 0, 750], [0, 0, 0], [1000, 0, 750]]),  # Invalid (No IC) -> Magenta LED 0+2
    ]:
        sim.positive_channels = pos_chs
        st_ins, st_tst, st_rem, _, _, _, _ = sim.run_cartridge_cycle(1, remove_after=False)
        assert st_ins == 3 and st_tst == 8
        assert sim.uc.mem_read(0x2000607D, 1)[0] == exp_mask
        assert sim.read_leds_rgb() == exp_leds, f"LED mismatch for mask=0x{exp_mask:02x}: {sim.read_leds_rgb()}"
        sim.virtual_sensor_pins = 0
        for _ in range(3):
            sim.call(0x08011ECC)
        assert sim.reader_status() == 4
        sim.tick_leds(1)

    # Verify Fluidic Fill failure -> status 6, Heater fail -> status 6, SWV Peak OOR -> status 7
    sim.positive_channels = {0, 3}
    sim.fluidic_fill_ok = False
    _, st_ffd, st_rem, _, _, _, _ = sim.run_cartridge_cycle(1)
    assert st_ffd == 6 and st_rem == 4
    sim.fluidic_fill_ok = True

    sim.heater_ok = False
    _, st_htr, st_rem, _, _, _, _ = sim.run_cartridge_cycle(1)
    assert st_htr == 6 and st_rem == 4
    sim.heater_ok = True

    sim.peak_in_range = False
    _, st_pk, st_rem, _, _, _, _ = sim.run_cartridge_cycle(1)
    assert st_pk == 7 and st_rem == 4
    sim.peak_in_range = True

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
    print(f"[PASS] {mode_name} full flash + reboot + version verify + un-stubbed clinical tests & LEDs + lock/error recovery")


def serve_unicorn(port: int, ble_mode: bool = True, preflash_configs: bool = True):
    """Run local HTTP JSON bridge exposing live Stm32UnicornSim to the browser GUI."""
    app_bin, assay_bin, chip_bin = load_payloads()
    lock = threading.Lock()
    state_box = {}

    def make_sim(ble: bool = ble_mode, v101: bool = False):
        s = Stm32UnicornSim(app_bin)
        s.ble_mode = ble
        if v101:
            s._put_ee(0xA8, "v1.0.1")
        s.cold_boot()
        if preflash_configs:
            s.uc.mem_write(CHIP_SLOT_ADDR, chip_bin)
            s.uc.mem_write(ASSAY_SLOT_ADDR, assay_bin)
        return s

    state_box["sim"] = make_sim()

    class UnicornBridgeHandler(BaseHTTPRequestHandler):
        def _send_json(self, code: int, obj: dict):
            raw = json.dumps(obj).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
            self.send_header("Access-Control-Allow-Headers", "Content-Type")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def log_message(self, format, *args):
            pass

        def do_OPTIONS(self):
            self._send_json(200, {"ok": True})

        def do_GET(self):
            if self.path == "/api/state":
                with lock:
                    sim = state_box["sim"]
                    sim.tick_leds(6)
                    self._send_json(200, sim.get_state_dict())
            else:
                self._send_json(404, {"error": "Not found"})

        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            body = json.loads(self.rfile.read(length).decode("utf-8")) if length > 0 else {}
            with lock:
                sim = state_box["sim"]
                if self.path == "/api/reset":
                    ble = bool(body.get("ble_mode", sim.ble_mode))
                    v101 = bool(body.get("v101_mode", False))
                    state_box["sim"] = make_sim(ble=ble, v101=v101)
                    self._send_json(200, state_box["sim"].get_state_dict())
                elif self.path == "/api/cmd":
                    cmd = str(body.get("cmd", "")).strip()
                    flag = int(body.get("flag", 1 if sim.ble_mode else 0))
                    payload = base64.b64decode(body["payload_b64"]) if body.get("payload_b64") else b""
                    if cmd == "ESP_OTA":
                        if payload and payload[0] == 0xE9:
                            sim.esp_slot_len = len(payload)
                            sim.esp_version = "v1.0.6"
                        self._send_json(200, {"ok": True, "state": sim.get_state_dict()})
                        return
                    ble_tx, usb_tx = sim.send_cmd(cmd, flag=flag, payload=payload)
                    if cmd == "CMD04" and sim.reset_requested:
                        sim.bootloader_apply_and_reboot()
                    self._send_json(200, {
                        "ble_tx_b64": base64.b64encode(ble_tx).decode("ascii"),
                        "usb_tx_b64": base64.b64encode(usb_tx).decode("ascii"),
                        "state": sim.get_state_dict(),
                    })
                elif self.path == "/api/cartridge":
                    action = body.get("action", "run")
                    if action == "remove":
                        sim.virtual_sensor_pins = 0
                        for _ in range(3):
                            sim.call(0x08011ECC)
                        sim.tick_leds(1)
                        self._send_json(200, {"log": "Cartridge removed.", "state": sim.get_state_dict()})
                        return
                    sid = int(body.get("sensor_id", 1))
                    sim.positive_channels = set(int(c) for c in body.get("positive_channels", [3]))
                    sim.fluidic_fill_ok = bool(body.get("fluidic_fill_ok", True))
                    sim.heater_ok = bool(body.get("heater_ok", True))
                    sim.peak_in_range = bool(body.get("peak_in_range", True))
                    sim.aducm355_ok = bool(body.get("aducm355_ok", True))
                    remove_after = bool(body.get("remove_after", False))
                    # Temporarily enable debug output gate so callResults & stage logs capture cleanly
                    prev_gate = sim.debug_gate()
                    sim.uc.mem_write(0x200005B4, b"\x01")
                    try:
                        _, _, _, _, _, _, log_out = sim.run_cartridge_cycle(sid, remove_after=remove_after)
                    except Exception as exc:
                        sim.uc.mem_write(0x2000607B, bytes([7]))
                        sim.tick_leds(1)
                        log_out = f"Error running cartridge test: {exc}"
                    finally:
                        sim.uc.mem_write(0x200005B4, bytes([prev_gate]))
                    self._send_json(200, {"log": log_out, "state": sim.get_state_dict()})
                else:
                    self._send_json(404, {"error": "Not found"})

    srv = HTTPServer(("127.0.0.1", port), UnicornBridgeHandler)
    print(f"Unicorn Cortex-M4F bridge listening on http://127.0.0.1:{port} (BLE mode={ble_mode})")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        print("\nShutting down Unicorn bridge.")


def main():
    parser = argparse.ArgumentParser(description="Metrix STM32 Unicorn Cortex-M4F harness & GUI server")
    parser.add_argument("--serve", action="store_true", help="Serve live HTTP JSON bridge for the browser GUI")
    parser.add_argument("--port", type=int, default=8676, help="Port for --serve (default: 8676)")
    parser.add_argument("--usb", action="store_true", help="Start --serve in USB-C UART mode instead of BLE")
    args = parser.parse_args()

    if args.serve:
        serve_unicorn(args.port, ble_mode=not args.usb)
        return

    t0 = time.time()
    app_bin, assay_bin, chip_bin = load_payloads()
    verify_update_and_clinical_tests("BLE (USART1 flag=1)", 1, app_bin, assay_bin, chip_bin)
    verify_update_and_clinical_tests("USB-C (USART2 flag=0)", 0, app_bin, assay_bin, chip_bin)
    print(f"ALL UNICORN E2E FLASH + REBOOT + 4 CLINICAL CARTRIDGE TESTS PASSED ({time.time() - t0:.2f}s)")


if __name__ == "__main__":
    main()
