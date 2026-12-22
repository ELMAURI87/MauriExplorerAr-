package com.mauridev.mauriexplorer.usb;

import java.io.IOException;
import java.util.ArrayList;
import java.util.List;

/**
 * Tabla de particiones (MBR y GPT) y firma del sistema de
 * archivos (v2.0.31). Espejo nativo de lib/domain/usb_direct.dart.
 * Creado por Mauricio Flores.
 */
public final class Partitions {
    private Partitions() {}

    public static final class Partition {
        public int index;
        public long startSector;
        public long sectorCount;
        public int sectorSize;
        public String typeLabel = "";
        /** fat, exfat, ntfs, ext, apfs, bitlocker o unknown. */
        public String fs = "unknown";

        public long sizeBytes() { return sectorCount * (long) sectorSize; }
        public boolean supported() {
            return fs.equals("fat") || fs.equals("exfat") || fs.equals("ntfs");
        }
        /** Los tres formatos de Mauricio se escriben de verdad. */
        public boolean writable() { return supported(); }
        public String fsLabel() {
            switch (fs) {
                case "fat": return "FAT32";
                case "exfat": return "exFAT";
                case "ntfs": return "NTFS";
                case "ext": return "ext2/3/4 (Linux)";
                case "apfs": return "APFS (Apple)";
                case "bitlocker": return "BitLocker (cifrada)";
                default: return "Formato no reconocido";
            }
        }
    }

    /** Vista de una partición como dispositivo de bloques. */
    public static final class PartitionDevice implements BlockDevice {
        private final BlockDevice dev;
        private final long offset;
        private final long count;

        public PartitionDevice(BlockDevice dev, Partition p) {
            this.dev = dev;
            this.offset = p.startSector;
            this.count = p.sectorCount;
        }

        @Override public int sectorSize() { return dev.sectorSize(); }
        @Override public long sectorCount() { return count; }
        @Override public byte[] read(long lba, int n) throws IOException {
            if (lba < 0 || lba + n > count) {
                throw new IOException("Lectura fuera de la partición");
            }
            return dev.read(offset + lba, n);
        }
        @Override public void write(long lba, byte[] data) throws IOException {
            int n = data.length / sectorSize();
            if (lba < 0 || lba + n > count) {
                throw new IOException("Escritura fuera de la partición");
            }
            dev.write(offset + lba, data);
        }
        @Override public void sync() throws IOException { dev.sync(); }
        @Override public void close() {}
    }

    /**
     * Enumera las particiones de la unidad y detecta el formato
     * de cada una leyendo su sector de arranque. Si no hay tabla
     * (superfloppy), la unidad entera es una partición.
     */
    public static List<Partition> scan(BlockDevice dev) throws IOException {
        int ss = dev.sectorSize();
        byte[] sector0 = dev.read(0, 1);
        List<Partition> parts = new ArrayList<>();
        if (isProtectiveMbr(sector0)) {
            parts = parseGpt(dev);
        }
        if (parts.isEmpty()) {
            parts = parseMbr(sector0, ss);
        }
        if (parts.isEmpty()) {
            Partition whole = new Partition();
            whole.startSector = 0;
            whole.sectorCount = dev.sectorCount();
            whole.sectorSize = ss;
            whole.typeLabel = "Sin tabla de particiones";
            parts.add(whole);
        }
        for (int i = 0; i < parts.size(); i++) {
            Partition p = parts.get(i);
            p.index = i;
            p.sectorSize = ss;
            try {
                int bootSectors = Math.max(1, 4096 / ss);
                byte[] boot = dev.read(p.startSector,
                        (int) Math.min(bootSectors, p.sectorCount));
                p.fs = detectFs(boot);
            } catch (IOException e) {
                p.fs = "unknown";
            }
        }
        return parts;
    }

    static boolean isProtectiveMbr(byte[] s0) {
        if (s0.length < 512 || (s0[510] & 0xFF) != 0x55
                || (s0[511] & 0xFF) != 0xAA) return false;
        for (int i = 0; i < 4; i++) {
            if ((s0[446 + i * 16 + 4] & 0xFF) == 0xEE) return true;
        }
        return false;
    }

    static List<Partition> parseMbr(byte[] s0, int sectorSize) {
        List<Partition> out = new ArrayList<>();
        if (s0.length < 512 || (s0[510] & 0xFF) != 0x55
                || (s0[511] & 0xFF) != 0xAA) return out;
        for (int i = 0; i < 4; i++) {
            int o = 446 + i * 16;
            int type = s0[o + 4] & 0xFF;
            long start = Le.u32(s0, o + 8);
            long count = Le.u32(s0, o + 12);
            if (type == 0 || count == 0) continue;
            Partition p = new Partition();
            p.startSector = start;
            p.sectorCount = count;
            p.sectorSize = sectorSize;
            p.typeLabel = String.format("MBR 0x%02x", type);
            out.add(p);
        }
        return out;
    }

    static List<Partition> parseGpt(BlockDevice dev) throws IOException {
        List<Partition> out = new ArrayList<>();
        int ss = dev.sectorSize();
        byte[] header = dev.read(1, 1);
        if (!"EFI PART".equals(Le.ascii(header, 0, 8))) return out;
        long entriesLba = Le.u64(header, 72);
        long entryCount = Le.u32(header, 80);
        long entrySize = Le.u32(header, 84);
        if (entrySize < 128 || entryCount == 0 || entryCount > 1024) {
            return out;
        }
        int entrySectors = (int) Le.alignUp(entryCount * entrySize, ss) / ss;
        byte[] entries = dev.read(entriesLba, entrySectors);
        for (int i = 0; i < entryCount; i++) {
            int o = (int) (i * entrySize);
            if (o + 56 > entries.length) break;
            boolean empty = true;
            for (int j = 0; j < 16; j++) {
                if (entries[o + j] != 0) { empty = false; break; }
            }
            if (empty) continue;
            long first = Le.u64(entries, o + 32);
            long last = Le.u64(entries, o + 40);
            if (last < first) continue;
            StringBuilder name = new StringBuilder();
            for (int j = 0; j < 36; j++) {
                int u = Le.u16(entries, o + 56 + j * 2);
                if (u == 0) break;
                name.append((char) u);
            }
            Partition p = new Partition();
            p.startSector = first;
            p.sectorCount = last - first + 1;
            p.sectorSize = ss;
            String n = name.toString().trim();
            p.typeLabel = n.isEmpty() ? "GPT" : "GPT · " + n;
            out.add(p);
        }
        return out;
    }

    /** Firma del sistema de archivos en el sector de arranque. */
    public static String detectFs(byte[] boot) {
        if (boot.length < 512) return "unknown";
        String oem = Le.ascii(boot, 3, 8);
        if (oem.equals("EXFAT   ")) return "exfat";
        if (oem.equals("NTFS    ")) return "ntfs";
        if (oem.equals("-FVE-FS-")) return "bitlocker";
        if (boot.length >= 36 && Le.ascii(boot, 32, 4).equals("NXSB")) {
            return "apfs";
        }
        int bps = Le.u16(boot, 11);
        int spc = boot[13] & 0xFF;
        boolean sig = (boot[510] & 0xFF) == 0x55 && (boot[511] & 0xFF) == 0xAA;
        boolean fatLabel = Le.ascii(boot, 82, 8).startsWith("FAT32")
                || Le.ascii(boot, 54, 8).startsWith("FAT");
        if (sig && (bps == 512 || bps == 1024 || bps == 2048 || bps == 4096)
                && spc != 0 && (spc & (spc - 1)) == 0
                && (fatLabel || Le.u16(boot, 14) != 0)) {
            return "fat";
        }
        if (boot.length >= 1082 && Le.u16(boot, 1080) == 0xEF53) return "ext";
        return "unknown";
    }

    /** Abre el motor del formato detectado. */
    public static UsbFs openFs(BlockDevice dev, Partition p) throws IOException {
        BlockDevice pd = new PartitionDevice(dev, p);
        switch (p.fs) {
            case "fat": return new FatFs(pd);
            case "exfat": return new ExFatFs(pd);
            case "ntfs": return new NtfsFs(pd);
            default:
                throw new UsbFs.UsbFsException(
                        "Esta partición es " + p.fsLabel()
                        + " y MauriExplorerAr no puede abrirla directamente. "
                        + "FAT32, exFAT y NTFS sí se abren sin formatear.");
        }
    }
}
