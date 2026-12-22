package com.mauridev.mauriexplorer.usb;

import java.nio.charset.StandardCharsets;

/** Lectura/escritura little-endian y textos. Creado por Mauricio Flores. */
final class Le {
    private Le() {}

    static int u8(byte[] b, int o) { return b[o] & 0xFF; }

    static int u16(byte[] b, int o) {
        return (b[o] & 0xFF) | ((b[o + 1] & 0xFF) << 8);
    }

    static long u32(byte[] b, int o) {
        return (b[o] & 0xFFL) | ((b[o + 1] & 0xFFL) << 8)
                | ((b[o + 2] & 0xFFL) << 16) | ((b[o + 3] & 0xFFL) << 24);
    }

    static long u64(byte[] b, int o) {
        return u32(b, o) | (u32(b, o + 4) << 32);
    }

    static void p16(byte[] b, int o, int v) {
        b[o] = (byte) v;
        b[o + 1] = (byte) (v >> 8);
    }

    static void p32(byte[] b, int o, long v) {
        b[o] = (byte) v;
        b[o + 1] = (byte) (v >> 8);
        b[o + 2] = (byte) (v >> 16);
        b[o + 3] = (byte) (v >> 24);
    }

    static void p64(byte[] b, int o, long v) {
        p32(b, o, v);
        p32(b, o + 4, v >> 32);
    }

    static String ascii(byte[] b, int o, int n) {
        return new String(b, o, n, StandardCharsets.US_ASCII);
    }

    static String utf16(byte[] b, int o, int chars) {
        return new String(b, o, chars * 2, StandardCharsets.UTF_16LE);
    }

    static void putUtf16(byte[] b, int o, String s) {
        byte[] raw = s.getBytes(StandardCharsets.UTF_16LE);
        System.arraycopy(raw, 0, b, o, Math.min(raw.length, b.length - o));
    }

    static long alignUp(long v, long a) {
        return ((v + a - 1) / a) * a;
    }
}
