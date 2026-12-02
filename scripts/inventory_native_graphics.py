"""Read-only x64 PE graphics-call inventory. Requires Capstone; never patches code.

Derived reports must live outside every Ocean Drive source tree. Function ranges
come from PE unwind records; leaf routines and generated code are not covered.
An indirect-call displacement is never treated as proof of a graphics interface.
"""

import argparse
import bisect
from collections import Counter, defaultdict, deque
import hashlib
import json
import mmap
from pathlib import Path
import struct

import capstone
from capstone.x86 import X86_OP_IMM, X86_OP_MEM, X86_REG_RIP


class Pe:
    def __init__(self, data):
        self.data = data
        if self.bytes(0, 2) != b"MZ":
            raise ValueError("not a DOS/PE image")
        pe = self.u32(0x3c)
        if self.bytes(pe, 4) != b"PE\0\0" or self.u16(pe + 4) != 0x8664:
            raise ValueError("requires an AMD64 PE image")
        count, optional_bytes = self.u16(pe + 6), self.u16(pe + 20)
        optional = pe + 24
        if optional_bytes < 112 or self.u16(optional) != 0x20b:
            raise ValueError("requires a PE32+ optional header")
        self.bytes(optional, optional_bytes)
        self.base = self.u64(optional + 24)
        self.header_bytes = self.u32(optional + 60)
        directory_count = min(self.u32(optional + 108), (optional_bytes - 112) // 8)
        self.directories = [struct.unpack_from("<II", data, optional + 112 + i * 8) for i in range(directory_count)]
        self.sections = []
        for i in range(count):
            at = optional + optional_bytes + i * 40
            self.bytes(at, 40)
            virtual_size, rva, raw_size, raw_at = struct.unpack_from("<IIII", data, at + 8)
            self.bytes(raw_at, raw_size)
            self.sections.append((rva, max(virtual_size, raw_size), raw_at, raw_size, self.u32(at + 36)))

    def bytes(self, at, size):
        if at < 0 or size < 0 or at + size > len(self.data):
            raise ValueError("out-of-file PE range")
        return self.data[at:at + size]

    def u16(self, at):
        return struct.unpack("<H", self.bytes(at, 2))[0]

    def u32(self, at):
        return struct.unpack("<I", self.bytes(at, 4))[0]

    def u64(self, at):
        return struct.unpack("<Q", self.bytes(at, 8))[0]

    def offset(self, rva, size=1):
        if 0 <= rva and rva + size <= min(self.header_bytes, len(self.data)):
            return rva
        for start, _, raw_at, raw_size, _ in self.sections:
            if start <= rva and rva + size <= start + raw_size:
                return raw_at + rva - start
        raise ValueError("RVA has no complete file backing")

    def directory(self, index):
        return self.directories[index] if index < len(self.directories) else (0, 0)

    def string(self, rva):
        at = self.offset(rva)
        limit = min(4096, len(self.data) - at)
        end = self.data.find(b"\0", at, at + limit)
        if end < 0:
            raise ValueError("unterminated PE import name")
        return self.bytes(at, end - at).decode("ascii", errors="replace")

    def imports(self):
        imports = {}
        for directory, stride, delayed in ((1, 20, False), (13, 32, True)):
            rva, size = self.directory(directory)
            if not rva or not size:
                continue
            at = self.offset(rva, size)
            for position in range(at, at + size - stride + 1, stride):
                fields = struct.unpack("<" + "I" * (stride // 4), self.bytes(position, stride))
                if not any(fields):
                    break
                if delayed:
                    attributes, name, _, iat, lookup, _, _, _ = fields
                    to_rva = (lambda value: value) if attributes & 1 else (lambda value: value - self.base)
                    name, iat, lookup = map(to_rva, (name, iat, lookup or iat))
                else:
                    lookup, _, _, name, iat = fields
                    lookup = lookup or iat
                dll = self.string(name)
                for i in range(min(len(self.data) // 8, 1_000_000)):
                    entry = self.u64(self.offset(lookup + i * 8, 8))
                    if entry == 0:
                        break
                    symbol = "#" + str(entry & 0xffff) if entry >> 63 else self.string(entry + 2)
                    imports[iat + i * 8] = {"dll": dll, "symbol": symbol, "delay": delayed}
                else:
                    raise ValueError("unterminated PE import thunk array")
        return imports

    def functions(self):
        rva, size = self.directory(3)
        if not rva or not size:
            return []
        at = self.offset(rva, size)
        functions = set()
        for position in range(at, at + size - 11, 12):
            start, end, _ = struct.unpack("<III", self.bytes(position, 12))
            if start == end == 0:
                continue
            if end <= start:
                raise ValueError("invalid PE unwind function range")
            self.offset(start, end - start)
            if not any(s <= start and end <= s + raw and flags & 0x20000000
                       for s, _, _, raw, flags in self.sections):
                raise ValueError("unwind function has no executable file backing")
            functions.add((start, end))
        return sorted(functions)


def import_target(pe, instruction, imports, decoder):
    operand = instruction.operands[0]
    if operand.type == X86_OP_MEM and operand.mem.base == X86_REG_RIP and operand.mem.index == 0:
        target = instruction.address + instruction.size + operand.mem.disp - pe.base
        return imports.get(target)
    if operand.type != X86_OP_IMM:
        return None
    # A direct call can enter an ordinary RIP-relative import jump thunk.
    target = operand.imm - pe.base
    try:
        at = pe.offset(target, 6)
        thunk = next(decoder.disasm(pe.bytes(at, 6), pe.base + target, count=1), None)
    except ValueError:
        return None
    if thunk and thunk.mnemonic == "jmp" and thunk.operands[0].type == X86_OP_MEM:
        memory = thunk.operands[0].mem
        if memory.base == X86_REG_RIP and memory.index == 0:
            return imports.get(thunk.address + thunk.size + memory.disp - pe.base)
    return None


def cursor_guard(pe, body, function, history, branch, decoder):
    """Structural candidate only: the same offsets can belong to non-GPU objects."""
    if len(history) != 2 or branch[2] not in ("ja", "jae", "jb", "jbe", "je", "jne", "jl", "jle", "jg", "jge"):
        return None
    load, compare = history
    if load[2] != "mov" or compare[2] != "cmp" or "0x18" not in load[3] or "0x30" not in compare[3]:
        return None
    def decode(site):
        relative = site[0] - pe.base - function
        return next(decoder.disasm(body[relative:relative + site[1]], site[0], count=1))
    a, b, jump = map(decode, (load, compare, branch))
    if len(a.operands) != 2 or len(b.operands) != 2:
        return None
    register, current = a.operands
    compared, end = b.operands
    if register.type != capstone.x86.X86_OP_REG or compared.type != capstone.x86.X86_OP_REG:
        return None
    if current.type != X86_OP_MEM or end.type != X86_OP_MEM or current.size != 8 or end.size != 8:
        return None
    if register.reg != compared.reg or current.mem.base != end.mem.base or not current.mem.base:
        return None
    if current.mem.base == X86_REG_RIP or current.mem.index or end.mem.index or current.mem.disp != 24 or end.mem.disp != 48:
        return None
    return {"function_rva": function, "load_rva": load[0] - pe.base,
            "branch_rva": branch[0] - pe.base, "branch": branch[2],
            "target_rva": jump.operands[0].imm - pe.base,
            "object_register": a.reg_name(current.mem.base), "graphics_type_proven": False}


def inventory(pe, seeds=(), caller_depth=1):
    imports = pe.imports()
    functions = pe.functions()
    starts = [start for start, _ in functions]
    lite = capstone.Cs(capstone.CS_ARCH_X86, capstone.CS_MODE_64)
    detail = capstone.Cs(capstone.CS_ARCH_X86, capstone.CS_MODE_64)
    detail.detail = True
    calls, incoming = {}, defaultdict(set)
    graphics_functions = set()
    counts = Counter()
    inline_guards = []
    for start, end in functions:
        if end - start > 32 << 20:
            counts["oversized_functions_not_decoded"] += 1
            continue
        body = pe.bytes(pe.offset(start, end - start), end - start)
        decoded = 0
        records = []
        history = deque(maxlen=2)
        for address, size, mnemonic, operands in lite.disasm_lite(body, pe.base + start):
            decoded += size
            site = (address, size, mnemonic, operands)
            guard = cursor_guard(pe, body, start, history, site, detail)
            if guard:
                inline_guards.append(guard)
            history.append(site)
            if mnemonic != "call":
                continue
            relative = address - pe.base - start
            instruction = next(detail.disasm(body[relative:relative + size], address, count=1))
            operand = instruction.operands[0]
            imported = import_target(pe, instruction, imports, detail)
            record = {"rva": address - pe.base, "size": size}
            if imported:
                record.update(kind="import", **imported)
                if any(token in imported["dll"].lower() for token in ("d3d", "dxgi")) or imported["dll"].lower() in ("xg.dll", "xg_x.dll"):
                    graphics_functions.add(start)
            elif operand.type == X86_OP_IMM:
                target = operand.imm - pe.base
                record.update(kind="direct", target_rva=target)
                index = bisect.bisect_right(starts, target) - 1
                if index >= 0 and functions[index][0] <= target < functions[index][1]:
                    incoming[functions[index][0]].add(start)
            elif operand.type == X86_OP_MEM:
                record.update(kind="indirect_memory", base=instruction.reg_name(operand.mem.base),
                              index=instruction.reg_name(operand.mem.index), displacement=operand.mem.disp)
            else:
                record.update(kind="indirect_register", register=instruction.reg_name(operand.reg))
            counts[record["kind"] + "_calls"] += 1
            records.append(record)
        counts["function_bytes"] += len(body)
        counts["undecoded_function_bytes"] += len(body) - decoded
        calls[start] = records
        if any(start <= seed < end for seed in seeds):
            graphics_functions.add(start)
    candidates = set(graphics_functions)
    frontier = candidates.copy()
    for _ in range(caller_depth):
        frontier = {caller for callee in frontier for caller in incoming[callee]} - candidates
        candidates.update(frontier)
    return {
        "schema": 1, "tool": "Ocean Drive native graphics inventory", "capstone": capstone.__version__,
        "counts": dict(counts, unwind_functions=len(functions), imports=len(imports),
                       graphics_seed_functions=len(graphics_functions), candidate_functions=len(candidates),
                       inline_guard_candidates=len(inline_guards),
                       inline_guard_functions=len({guard["function_rva"] for guard in inline_guards})),
        "caller_depth": caller_depth, "explicit_seed_rvas": list(seeds),
        "limitations": ["Only file-backed PE unwind-function ranges are decoded; leaf/generated code is not covered.",
                        "Linear decoding can include inline data or unreachable bytes; control flow and ABI still require validation.",
                        "Decoded calls are static sites, not execution counts or measured costs.",
                        "Indirect memory/register calls have unresolved object types; offsets do not prove graphics interfaces.",
                        "Cursor/end guard patterns are structural candidates; non-graphics objects can use the same layout.",
                        "Graphics imports and explicit seeds identify investigation candidates, not approved binary patches."],
        "candidates": [{"rva": start, "end_rva": end, "seed": start in graphics_functions,
                        "calls": calls.get(start, [])} for start, end in functions if start in candidates],
        "inline_guard_candidates": inline_guards,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--seed-rva", action="append", default=[], type=lambda value: int(value, 0))
    parser.add_argument("--caller-depth", type=int, default=1, choices=range(5))
    args = parser.parse_args()
    output = args.output.resolve()
    if any((parent / ".victory-root").exists() for parent in (output, *output.parents)):
        parser.error("derived output must be outside every source tree")
    if output.exists():
        parser.error("output already exists; choose a new path")
    with args.image.open("rb") as source, mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ) as data:
        report = inventory(Pe(data), args.seed_rva, args.caller_depth)
        report["source_sha256"] = hashlib.sha256(data).hexdigest()
        report["source_bytes"] = len(data)
    output.parent.mkdir(parents=True, exist_ok=True)
    with output.open("x", encoding="utf-8") as destination:
        json.dump(report, destination, indent=2)
        destination.write("\n")
    print(json.dumps(report["counts"], sort_keys=True))
    print("Read-only inventory written to", output)


if __name__ == "__main__":
    main()
