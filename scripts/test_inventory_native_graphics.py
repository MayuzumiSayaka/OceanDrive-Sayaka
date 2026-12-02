"""Synthetic PE fixtures only; no game code or extracted metadata."""

import contextlib
import io
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch

from inventory_native_graphics import Pe, inventory, main


def fixture():
    data = bytearray(0x800)
    data[:2] = b"MZ"
    struct.pack_into("<I", data, 0x3c, 0x80)
    data[0x80:0x84] = b"PE\0\0"
    struct.pack_into("<HH", data, 0x84, 0x8664, 3)
    struct.pack_into("<H", data, 0x94, 0xf0)
    struct.pack_into("<H", data, 0x98, 0x20b)
    struct.pack_into("<Q", data, 0xb0, 0x140000000)
    struct.pack_into("<I", data, 0xd4, 0x200)
    struct.pack_into("<I", data, 0x104, 16)
    struct.pack_into("<II", data, 0x110, 0x2000, 40)
    struct.pack_into("<II", data, 0x120, 0x3000, 24)
    for i, (rva, raw, flags) in enumerate(((0x1000, 0x200, 0x60000020),
                                           (0x2000, 0x400, 0x40000040), (0x3000, 0x600, 0x40000040))):
        at = 0x188 + i * 40
        struct.pack_into("<IIII", data, at + 8, 0x200, rva, 0x200, raw)
        struct.pack_into("<I", data, at + 36, flags)
    code = b"\xff\x15" + struct.pack("<i", 0x2050 - 0x1006)
    code += b"\xe8" + struct.pack("<i", 0x1100 - 0x100b)
    code += b"\xff\x90\x20\x01\x00\x00\xff\xd0\xc3"
    data[0x200:0x200 + len(code)] = code
    data[0x240:0x246] = b"\xe8" + struct.pack("<i", 0x1000 - 0x1045) + b"\xc3"
    data[0x300:0x306] = b"\xff\x25" + struct.pack("<i", 0x2050 - 0x1106)
    struct.pack_into("<IIIII", data, 0x400, 0x2040, 0, 0, 0x2080, 0x2050)
    struct.pack_into("<Q", data, 0x440, 0x2090)
    struct.pack_into("<Q", data, 0x450, 0x2090)
    data[0x480:0x48d] = b"d3d12_x.dll\0\0"
    name = b"CreateGraphicsDevice\0"
    data[0x492:0x492 + len(name)] = name
    struct.pack_into("<III", data, 0x600, 0x1000, 0x1000 + len(code), 0)
    struct.pack_into("<III", data, 0x60c, 0x1040, 0x1046, 0)
    return data


class InventoryTests(unittest.TestCase):
    def test_import_thunk_register_and_untyped_vtable_calls_remain_distinct(self):
        report = inventory(Pe(fixture()))
        self.assertEqual(report["counts"]["import_calls"], 2)
        self.assertEqual(report["counts"]["direct_calls"], 1)
        self.assertEqual(report["counts"]["indirect_memory_calls"], 1)
        self.assertEqual(report["counts"]["indirect_register_calls"], 1)
        self.assertEqual(report["counts"]["undecoded_function_bytes"], 0)
        self.assertEqual([function["rva"] for function in report["candidates"]], [0x1000, 0x1040])
        indirect = report["candidates"][0]["calls"][2]
        self.assertEqual((indirect["kind"], indirect["displacement"]), ("indirect_memory", 0x120))
        self.assertNotIn("dll", indirect, "a familiar slot is not proof of a graphics call")
        self.assertEqual(len(inventory(Pe(fixture()), caller_depth=0)["candidates"]), 1)

    def test_delay_imports_and_ordinals_are_preserved(self):
        data = fixture()
        struct.pack_into("<II", data, 0x110, 0, 0)
        struct.pack_into("<II", data, 0x170, 0x20c0, 64)
        struct.pack_into("<IIIIIIII", data, 0x4c0, 1, 0x2080, 0, 0x2130, 0x2120, 0, 0, 0)
        struct.pack_into("<Q", data, 0x520, (1 << 63) | 73)
        imported = Pe(data).imports()[0x2130]
        self.assertEqual((imported["symbol"], imported["delay"]), ("#73", True))

    def test_unbacked_and_nonexecutable_function_ranges_are_rejected(self):
        with self.assertRaises(ValueError):
            Pe(fixture()).offset(0x11ff, 2)
        data = fixture()
        struct.pack_into("<II", data, 0x600, 0x2000, 0x2010)
        with self.assertRaises(ValueError):
            Pe(data).functions()
        with self.assertRaises(ValueError):
            Pe(fixture()[:200])

    def test_inline_cursor_guards_require_matching_object_and_pointer_registers(self):
        data = fixture()
        code = b"\x48\x8b\x4f\x18\x48\x3b\x4f\x30\x72\x02\x90\x90\xc3"
        data[0x200:0x200 + len(code)] = code
        struct.pack_into("<I", data, 0x604, 0x1000 + len(code))
        report = inventory(Pe(data), caller_depth=0)
        self.assertEqual(report["counts"]["inline_guard_candidates"], 1)
        guard = report["inline_guard_candidates"][0]
        self.assertEqual((guard["object_register"], guard["load_rva"], guard["target_rva"]), ("rdi", 0x1000, 0x100c))
        self.assertFalse(guard["graphics_type_proven"])
        data[0x206] = 0x4e  # The compared end now belongs to RSI, not RDI.
        self.assertEqual(inventory(Pe(data))["counts"]["inline_guard_candidates"], 0)

    def test_cli_refuses_source_tree_output_without_creating_it(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / ".victory-root").touch()
            output = root / "missing" / "report.json"
            with patch("sys.argv", ["inventory", "unused.exe", "--output", str(output)]):
                with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error:
                    main()
            self.assertEqual(error.exception.code, 2)
            self.assertFalse(output.exists())


if __name__ == "__main__":
    unittest.main()
