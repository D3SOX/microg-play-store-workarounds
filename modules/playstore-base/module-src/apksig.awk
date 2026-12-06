# Finds the signing certificate of an APK in three steps. Each step reads bytes
# of the APK as hex (od -An -v -tx1), and -v mode= selects the step:
#
#   eocd   Input: the end of the file, starting at offset base.
#          Prints the offset of the ZIP central directory.
#   block  Input: the 24 bytes before the central directory at offset cd.
#          Prints the offset and length of the APK Signing Block's ID-value pairs.
#   cert   Input: those pairs, starting at offset base.
#          Prints the offset and length of the first certificate of the first
#          signer in the v3 signature scheme block, or else the v2 block.
#
# Exits 1 when the input does not have the expected structure. All numbers in
# the format are little-endian.

function hv(x) {
    return (index(HEX, substr(x, 1, 1)) - 1) * 16 + index(HEX, substr(x, 2, 1)) - 1
}

function u32(p) {
    return hv(b[p]) + hv(b[p + 1]) * 256 + hv(b[p + 2]) * 65536 + hv(b[p + 3]) * 16777216
}

# Reads the length prefix at p of a field that must end by end. Sets FIELD to
# the position of the field's content and returns its length, or fails.
function field(p, end,    len) {
    if (p + 3 > end) fail()
    len = u32(p)
    if (p + 3 + len > end) fail()
    FIELD = p + 4
    return len
}

function fail() {
    exit 1
}

BEGIN { HEX = "0123456789abcdef" }

{ for (i = 1; i <= NF; i++) b[++n] = tolower($i) }

END {
    if (mode == "eocd") {
        # The end of central directory record is 22 bytes plus a comment.
        for (i = n - 21; i >= 1; i--) {
            if (b[i] == "50" && b[i + 1] == "4b" && b[i + 2] == "05" && b[i + 3] == "06" &&
                hv(b[i + 20]) + hv(b[i + 21]) * 256 == n - i - 21) {
                print u32(i + 16)
                exit 0
            }
        }
        exit 1
    }
    if (mode == "block") {
        # Size of the block (8 bytes, not counting itself), then "APK Sig Block 42".
        if (n != 24 || b[5] b[6] b[7] b[8] != "00000000") exit 1
        magic = ""
        for (i = 9; i <= 24; i++) magic = magic b[i]
        if (magic != "41504b2053696720426c6f636b203432") exit 1
        size = u32(1)
        if (size < 24 || cd - size - 8 < 0) exit 1
        print cd - size, size - 24
        exit 0
    }
    if (mode == "cert") {
        # Pairs of an 8-byte length, a 4-byte ID, and the value.
        p = 1
        while (p + 11 <= n) {
            if (b[p + 4] b[p + 5] b[p + 6] b[p + 7] != "00000000") exit 1
            len = u32(p)
            if (len < 4 || p + 7 + len > n) exit 1
            id = u32(p + 8)
            if (id == 4031998144) { v3 = p + 12; v3len = len - 4 }  # 0xf05368c0
            if (id == 1896449818) { v2 = p + 12; v2len = len - 4 }  # 0x7109871a
            p += 8 + len
        }
        if (v3) { q = v3; end = v3 + v3len - 1 }
        else if (v2) { q = v2; end = v2 + v2len - 1 }
        else exit 1
        # Signers, the first signer, its signed data, then the digests (skipped),
        # the certificates, and the first certificate.
        for (k = 1; k <= 3; k++) {
            len = field(q, end)
            q = FIELD
            end = q + len - 1
        }
        len = field(q, end)
        q = FIELD + len
        len = field(q, end)
        q = FIELD
        end = q + len - 1
        len = field(q, end)
        if (len < 1) exit 1
        print base + FIELD - 1, len
        exit 0
    }
    exit 1
}
