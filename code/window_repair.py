"""Recovery for a single whitespace-free run rejected by the original splitter."""
def split_run(text, offset, limit, overlap, count):
    if count(text) <= limit:
        return [(offset, text)]
    if len(text) < 2:
        raise ValueError(f"One character exceeds the tokenizer budget at offset {offset}")
    mid = len(text) // 2
    # Overlap is in original characters inside a run; cap it so both children shrink.
    pad = min(overlap, len(text) // 4)
    left_end, right_start = mid + (pad + 1) // 2, mid - pad // 2
    return (split_run(text[:left_end], offset, limit, overlap, count)
            + split_run(text[right_start:], offset + right_start, limit, overlap, count))


def compatible(saved, current, old_hashes):
    if saved == current:
        return True
    if "text_field" in current:
        return False
    # 5b7e292: same description inference and splitter before the abstract pilot gate.
    if saved == dict(current,
                     runner_sha256="3a53dc1afd4a0fb64d818a203d6cdfb2ba714ee316bbbd3c3b25941e7972e346",
                     window_repair_sha256="334feb72fd70abfe38a4c212cf7d5b15a17aae9707bf2a70907223f51b76f36a"):
        return True
    # Old scorers could not commit a group containing an oversized window.
    legacy = {k: v for k, v in current.items() if k != "window_repair_sha256"}
    legacy.update(old_hashes)
    return saved == legacy
