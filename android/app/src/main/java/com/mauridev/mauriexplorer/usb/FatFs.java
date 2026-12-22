package com.mauridev.mauriexplorer.usb;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.Calendar;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * FAT12/16/32 con lectura y escritura (v2.0.31): la USB se lee
 * directamente por el puerto, monte o no Android la unidad.
 * Nombres largos (LFN), crear carpeta, renombrar/mover, borrar
 * y copiar en ambos sentidos. Creado por Mauricio Flores.
 */
public final class FatFs implements UsbFs {
    private final BlockDevice dev;
    private final int sectorSize;
    private final int sectorsPerCluster;
    private final int clusterBytes;
    private final long fatStart;
    private final long fatSectors;
    private final int numFats;
    private final long rootDirSectors;
    private final long dataStart;
    private final long totalSectors;
    private final long clusterCount;
    private final int fatType; // 12, 16 o 32
    private final long rootCluster;
    private final String volumeLabel;
    private long allocHint = 2;
    private long cachedFree = -1;

    // Caché de sectores de la FAT (la primera copia manda; al
    // volcar se escribe en todas las copias).
    private final Map<Long, byte[]> fatCache = new HashMap<>();
    private final java.util.Set<Long> fatDirty = new java.util.HashSet<>();

    public FatFs(BlockDevice dev) throws IOException {
        this.dev = dev;
        byte[] bs = dev.read(0, 1);
        sectorSize = Le.u16(bs, 11);
        if (sectorSize != dev.sectorSize()) {
            throw new UsbFsException(
                    "La unidad FAT usa sectores de " + sectorSize
                    + " bytes y el puerto los entrega de "
                    + dev.sectorSize() + "; no se puede abrir con seguridad.");
        }
        sectorsPerCluster = bs[13] & 0xFF;
        int reserved = Le.u16(bs, 14);
        numFats = bs[16] & 0xFF;
        int rootEntries = Le.u16(bs, 17);
        long total16 = Le.u16(bs, 19);
        long fat16 = Le.u16(bs, 22);
        long total32 = Le.u32(bs, 32);
        long fat32 = Le.u32(bs, 36);
        totalSectors = total16 != 0 ? total16 : total32;
        fatSectors = fat16 != 0 ? fat16 : fat32;
        fatStart = reserved;
        rootDirSectors = ((long) rootEntries * 32 + sectorSize - 1) / sectorSize;
        dataStart = reserved + (long) numFats * fatSectors + rootDirSectors;
        long dataSectors = totalSectors - dataStart;
        clusterCount = sectorsPerCluster == 0 ? 0
                : dataSectors / sectorsPerCluster;
        clusterBytes = sectorsPerCluster * sectorSize;
        // Una memoria pequeña puede venir formateada FAT32 con
        // pocos clústeres: manda el BPB (tamaño FAT de 32 bits y
        // raíz por clúster), no solo el recuento de clústeres.
        if (fat16 == 0 && fat32 != 0) fatType = 32;
        else if (clusterCount < 4085) fatType = 12;
        else if (clusterCount < 65525) fatType = 16;
        else fatType = 32;
        rootCluster = fatType == 32 ? Le.u32(bs, 44) : 0;
        String label = fatType == 32 ? Le.ascii(bs, 71, 11)
                : Le.ascii(bs, 43, 11);
        volumeLabel = label.trim().equals("NO NAME") ? "" : label.trim();
        if (sectorsPerCluster == 0 || numFats == 0 || fatSectors == 0
                || clusterCount <= 0) {
            throw new UsbFsException(
                    "La tabla FAT de esta unidad no es válida o está dañada.");
        }
    }

    @Override public String kind() { return "fat"; }
    @Override public boolean writable() { return true; }
    @Override public long totalBytes() { return clusterCount * clusterBytes; }

    @Override public String label() throws IOException {
        // La etiqueta de volumen de la raíz manda sobre la del BPB.
        try {
            for (RawEntry e : readDir(rootCluster)) {
                if ((e.attr & 0x08) != 0 && (e.attr & 0x10) == 0) {
                    return e.shortName.trim();
                }
            }
        } catch (IOException ignored) {}
        return volumeLabel;
    }

    @Override public synchronized long freeBytes() throws IOException {
        if (cachedFree >= 0) return cachedFree;
        long free = 0;
        for (long c = 2; c < clusterCount + 2; c++) {
            if (fatGet(c) == 0) free++;
        }
        cachedFree = free * clusterBytes;
        return cachedFree;
    }

    // ── FAT ────────────────────────────────────────────────────

    private byte[] fatSector(long sectorIndex) throws IOException {
        byte[] s = fatCache.get(sectorIndex);
        if (s == null) {
            if (fatCache.size() > 512) flushFat();
            s = dev.read(fatStart + sectorIndex, 1);
            fatCache.put(sectorIndex, s);
        }
        return s;
    }

    private long fatGet(long cluster) throws IOException {
        if (fatType == 32) {
            long off = cluster * 4;
            byte[] s = fatSector(off / sectorSize);
            return Le.u32(s, (int) (off % sectorSize)) & 0x0FFFFFFFL;
        } else if (fatType == 16) {
            long off = cluster * 2;
            byte[] s = fatSector(off / sectorSize);
            return Le.u16(s, (int) (off % sectorSize));
        } else {
            long off = cluster + cluster / 2;
            byte[] s = fatSector(off / sectorSize);
            int i = (int) (off % sectorSize);
            int v = s[i] & 0xFF;
            if (i + 1 < sectorSize) v |= (s[i + 1] & 0xFF) << 8;
            else {
                byte[] next = fatSector(off / sectorSize + 1);
                v |= (next[0] & 0xFF) << 8;
            }
            return (cluster & 1) == 0 ? v & 0xFFF : (v >> 4) & 0xFFF;
        }
    }

    private void fatSet(long cluster, long value) throws IOException {
        cachedFree = -1;
        if (fatType == 32) {
            long off = cluster * 4;
            long si = off / sectorSize;
            byte[] s = fatSector(si);
            int i = (int) (off % sectorSize);
            long cur = Le.u32(s, i);
            Le.p32(s, i, (cur & 0xF0000000L) | (value & 0x0FFFFFFFL));
            fatDirty.add(si);
        } else if (fatType == 16) {
            long off = cluster * 2;
            long si = off / sectorSize;
            byte[] s = fatSector(si);
            Le.p16(s, (int) (off % sectorSize), (int) value);
            fatDirty.add(si);
        } else {
            long off = cluster + cluster / 2;
            long si = off / sectorSize;
            byte[] s = fatSector(si);
            int i = (int) (off % sectorSize);
            int cur = s[i] & 0xFF;
            boolean spans = i + 1 >= sectorSize;
            byte[] next = spans ? fatSector(si + 1) : s;
            int hi = spans ? next[0] & 0xFF : s[i + 1] & 0xFF;
            int v = cur | (hi << 8);
            if ((cluster & 1) == 0) v = (v & 0xF000) | (int) (value & 0xFFF);
            else v = (v & 0x000F) | ((int) (value & 0xFFF) << 4);
            s[i] = (byte) v;
            fatDirty.add(si);
            if (spans) {
                next[0] = (byte) (v >> 8);
                fatDirty.add(si + 1);
            } else {
                s[i + 1] = (byte) (v >> 8);
            }
        }
    }

    private long eoc() {
        return fatType == 32 ? 0x0FFFFFFF : fatType == 16 ? 0xFFFF : 0xFFF;
    }

    private boolean isEoc(long v) {
        return fatType == 32 ? v >= 0x0FFFFFF8
                : fatType == 16 ? v >= 0xFFF8 : v >= 0xFF8;
    }

    private void flushFat() throws IOException {
        for (long si : fatDirty) {
            byte[] s = fatCache.get(si);
            if (s == null) continue;
            for (int f = 0; f < numFats; f++) {
                dev.write(fatStart + (long) f * fatSectors + si, s);
            }
        }
        fatDirty.clear();
        fatCache.clear();
    }

    private long allocCluster() throws IOException {
        for (long scanned = 0; scanned < clusterCount; scanned++) {
            long c = allocHint + scanned;
            if (c >= clusterCount + 2) c -= clusterCount;
            if (c < 2) continue;
            if (fatGet(c) == 0) {
                fatSet(c, eoc());
                allocHint = c + 1;
                if (allocHint >= clusterCount + 2) allocHint = 2;
                return c;
            }
        }
        throw new UsbFsException("La USB está llena: no queda espacio libre.");
    }

    private void freeChain(long first) throws IOException {
        long c = first;
        long guard = 0;
        while (c >= 2 && !isEoc(c) && guard++ <= clusterCount + 2) {
            long next = fatGet(c);
            fatSet(c, 0);
            c = next;
        }
    }

    private List<Long> chain(long first) throws IOException {
        List<Long> out = new ArrayList<>();
        long c = first;
        while (c >= 2 && !isEoc(c) && out.size() <= clusterCount + 2) {
            out.add(c);
            c = fatGet(c);
        }
        return out;
    }

    private long clusterLba(long cluster) {
        return dataStart + (cluster - 2) * sectorsPerCluster;
    }

    private byte[] readCluster(long cluster) throws IOException {
        return dev.read(clusterLba(cluster), sectorsPerCluster);
    }

    private void writeCluster(long cluster, byte[] data) throws IOException {
        dev.write(clusterLba(cluster), data);
    }

    // ── Directorios ────────────────────────────────────────────

    private static final class RawEntry {
        String name;          // nombre largo si lo hay
        String shortName;     // 8.3 con punto
        int attr;
        long firstCluster;
        long size;
        long modifiedMs;
        int slot;             // índice de la entrada corta en el dir
        int slotCount;        // entradas LFN + corta
    }

    private byte[] readDirBytes(long dirCluster) throws IOException {
        if (dirCluster == 0) {
            // Raíz FAT12/16: región fija tras las FAT.
            long rootStart = fatStart + (long) numFats * fatSectors;
            return dev.read(rootStart, (int) rootDirSectors);
        }
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        for (long c : chain(dirCluster)) {
            byte[] data = readCluster(c);
            out.write(data, 0, data.length);
        }
        return out.toByteArray();
    }

    private void writeDirBytes(long dirCluster, byte[] data) throws IOException {
        if (dirCluster == 0) {
            long rootStart = fatStart + (long) numFats * fatSectors;
            dev.write(rootStart, data);
            return;
        }
        List<Long> clusters = chain(dirCluster);
        int needed = (data.length + clusterBytes - 1) / clusterBytes;
        while (clusters.size() < needed) {
            long nc = allocCluster();
            fatSet(clusters.get(clusters.size() - 1), nc);
            clusters.add(nc);
        }
        for (int i = 0; i < clusters.size(); i++) {
            byte[] chunk = new byte[clusterBytes];
            int from = i * clusterBytes;
            int len = Math.min(clusterBytes, data.length - from);
            if (len > 0) System.arraycopy(data, from, chunk, 0, len);
            writeCluster(clusters.get(i), chunk);
        }
    }

    private List<RawEntry> readDir(long dirCluster) throws IOException {
        return parseDir(readDirBytes(dirCluster));
    }

    private List<RawEntry> parseDir(byte[] data) {
        List<RawEntry> out = new ArrayList<>();
        StringBuilder lfn = null;
        int lfnStart = -1;
        int slots = data.length / 32;
        for (int i = 0; i < slots; i++) {
            int o = i * 32;
            int first = data[o] & 0xFF;
            if (first == 0x00) break;
            if (first == 0xE5) { lfn = null; lfnStart = -1; continue; }
            int attr = data[o + 11] & 0xFF;
            if (attr == 0x0F) {
                // Entrada de nombre largo.
                if (lfn == null) { lfn = new StringBuilder(); lfnStart = i; }
                StringBuilder part = new StringBuilder();
                int[] ranges = {1, 11, 14, 26, 28, 32};
                for (int r = 0; r < ranges.length; r += 2) {
                    for (int j = ranges[r]; j < ranges[r + 1]; j += 2) {
                        int u = Le.u16(data, o + j);
                        if (u == 0 || u == 0xFFFF) break;
                        part.append((char) u);
                    }
                }
                lfn.insert(0, part.toString());
                continue;
            }
            RawEntry e = new RawEntry();
            e.attr = attr;
            String base = Le.ascii(data, o, 8).trim();
            String ext = Le.ascii(data, o + 8, 3).trim();
            if ((data[o] & 0xFF) == 0x05) base = "¥" + base.substring(1);
            e.shortName = ext.isEmpty() ? base : base + "." + ext;
            e.name = lfn != null && lfn.length() > 0
                    ? lfn.toString() : e.shortName;
            e.firstCluster = (Le.u16(data, o + 20) << 16)
                    | Le.u16(data, o + 26);
            e.size = Le.u32(data, o + 28);
            e.modifiedMs = dosToMs(Le.u16(data, o + 24), Le.u16(data, o + 22));
            e.slot = i;
            e.slotCount = lfnStart >= 0 ? i - lfnStart + 1 : 1;
            lfn = null;
            lfnStart = -1;
            if (e.name.equals(".") || e.name.equals("..")) continue;
            out.add(e);
        }
        return out;
    }

    private static long dosToMs(int date, int time) {
        if (date == 0) return 0;
        Calendar cal = Calendar.getInstance();
        cal.set(Calendar.YEAR, 1980 + ((date >> 9) & 0x7F));
        cal.set(Calendar.MONTH, Math.max(0, ((date >> 5) & 0x0F) - 1));
        cal.set(Calendar.DAY_OF_MONTH, Math.max(1, date & 0x1F));
        cal.set(Calendar.HOUR_OF_DAY, (time >> 11) & 0x1F);
        cal.set(Calendar.MINUTE, (time >> 5) & 0x3F);
        cal.set(Calendar.SECOND, (time & 0x1F) * 2);
        cal.set(Calendar.MILLISECOND, 0);
        return cal.getTimeInMillis();
    }

    private static int[] msToDos(long ms) {
        Calendar cal = Calendar.getInstance();
        cal.setTimeInMillis(ms <= 0 ? System.currentTimeMillis() : ms);
        int year = Math.max(1980, cal.get(Calendar.YEAR));
        int date = ((year - 1980) << 9)
                | ((cal.get(Calendar.MONTH) + 1) << 5)
                | cal.get(Calendar.DAY_OF_MONTH);
        int time = (cal.get(Calendar.HOUR_OF_DAY) << 11)
                | (cal.get(Calendar.MINUTE) << 5)
                | (cal.get(Calendar.SECOND) / 2);
        return new int[]{date, time};
    }

    /** Resuelve una ruta: devuelve (cluster del padre, entrada). */
    private static final class Resolved {
        long parentCluster;
        RawEntry entry; // null si es la raíz
    }

    private Resolved resolve(String path) throws IOException {
        String[] parts = Paths.parts(path);
        Resolved r = new Resolved();
        r.parentCluster = rootCluster;
        long current = rootCluster;
        for (int i = 0; i < parts.length; i++) {
            RawEntry found = null;
            for (RawEntry e : readDir(current)) {
                if (e.name.equalsIgnoreCase(parts[i])
                        || e.shortName.equalsIgnoreCase(parts[i])) {
                    found = e;
                    break;
                }
            }
            if (found == null) {
                throw new UsbFsException(
                        "No se encuentra «" + parts[i] + "» en la USB.");
            }
            r.parentCluster = current;
            r.entry = found;
            if (i < parts.length - 1) {
                if ((found.attr & 0x10) == 0) {
                    throw new UsbFsException(
                            "«" + parts[i] + "» no es una carpeta.");
                }
                current = found.firstCluster;
            }
        }
        return r;
    }

    @Override public synchronized List<Entry> list(String path)
            throws IOException {
        long dirCluster;
        if (Paths.parts(path).length == 0) {
            dirCluster = rootCluster;
        } else {
            Resolved r = resolve(path);
            if ((r.entry.attr & 0x10) == 0) {
                throw new UsbFsException("«" + Paths.name(path)
                        + "» no es una carpeta.");
            }
            dirCluster = r.entry.firstCluster;
        }
        List<Entry> out = new ArrayList<>();
        for (RawEntry e : readDir(dirCluster)) {
            if ((e.attr & 0x08) != 0) continue; // etiqueta de volumen
            out.add(new Entry(e.name, (e.attr & 0x10) != 0,
                    (e.attr & 0x10) != 0 ? 0 : e.size, e.modifiedMs));
        }
        return out;
    }

    @Override public synchronized InputStream openRead(String path)
            throws IOException {
        Resolved r = resolve(path);
        if ((r.entry.attr & 0x10) != 0) {
            throw new UsbFsException("«" + Paths.name(path)
                    + "» es una carpeta, no un archivo.");
        }
        final List<Long> clusters = chain(r.entry.firstCluster);
        final long size = r.entry.size;
        return new InputStream() {
            private int clusterIndex = 0;
            private byte[] buf = new byte[0];
            private int pos = 0;
            private long remaining = size;

            @Override public int read() throws IOException {
                byte[] one = new byte[1];
                int n = read(one, 0, 1);
                return n < 0 ? -1 : one[0] & 0xFF;
            }

            @Override public int read(byte[] b, int off, int len)
                    throws IOException {
                if (remaining <= 0) return -1;
                if (pos >= buf.length) {
                    if (clusterIndex >= clusters.size()) return -1;
                    synchronized (FatFs.this) {
                        buf = readCluster(clusters.get(clusterIndex++));
                    }
                    pos = 0;
                }
                int n = (int) Math.min(len,
                        Math.min(buf.length - pos, remaining));
                System.arraycopy(buf, pos, b, off, n);
                pos += n;
                remaining -= n;
                return n;
            }
        };
    }

    // ── Escritura ──────────────────────────────────────────────

    private static int lfnChecksum(byte[] shortName11) {
        int sum = 0;
        for (int i = 0; i < 11; i++) {
            sum = (((sum & 1) << 7) + (sum >> 1) + (shortName11[i] & 0xFF))
                    & 0xFF;
        }
        return sum;
    }

    private byte[] makeShortName(String name, List<RawEntry> siblings) {
        String upper = name.toUpperCase();
        int dot = upper.lastIndexOf('.');
        String base = dot > 0 ? upper.substring(0, dot) : upper;
        String ext = dot > 0 ? upper.substring(dot + 1) : "";
        base = base.replaceAll("[^A-Z0-9$%'-_@~`!(){}^#&]", "_");
        ext = ext.replaceAll("[^A-Z0-9$%'-_@~`!(){}^#&]", "_");
        if (base.isEmpty()) base = "ARCHIVO";
        java.util.Set<String> used = new java.util.HashSet<>();
        for (RawEntry e : siblings) used.add(e.shortName.toUpperCase());
        for (int n = 0; ; n++) {
            String tail = n == 0 ? "" : "~" + n;
            String b = base.length() + tail.length() > 8
                    ? base.substring(0, 8 - tail.length()) + tail
                    : base + tail;
            String e = ext.length() > 3 ? ext.substring(0, 3) : ext;
            String candidate = e.isEmpty() ? b : b + "." + e;
            if (!used.contains(candidate)) {
                byte[] out = new byte[11];
                java.util.Arrays.fill(out, (byte) ' ');
                byte[] bb = b.getBytes(java.nio.charset.StandardCharsets.US_ASCII);
                System.arraycopy(bb, 0, out, 0, Math.min(8, bb.length));
                byte[] ee = e.getBytes(java.nio.charset.StandardCharsets.US_ASCII);
                System.arraycopy(ee, 0, out, 8, Math.min(3, ee.length));
                return out;
            }
        }
    }

    /** Crea la entrada (LFN + corta) en una carpeta. */
    private void createEntry(long dirCluster, String name, int attr,
                             long firstCluster, long size) throws IOException {
        Paths.checkName(name);
        byte[] data = readDirBytes(dirCluster);
        List<RawEntry> siblings = parseDir(data);
        for (RawEntry e : siblings) {
            if (e.name.equalsIgnoreCase(name)) {
                throw new UsbFsException(
                        "Ya existe «" + name + "» en esa carpeta de la USB.");
            }
        }
        byte[] shortName = makeShortName(name, siblings);
        boolean needLfn = !name.equals(shortDisplay(shortName));
        int lfnCount = needLfn ? (name.length() + 12) / 13 : 0;
        int needed = lfnCount + 1;
        int slot = findFreeSlots(data, needed);
        if (slot < 0) {
            if (dirCluster == 0) {
                throw new UsbFsException(
                        "La carpeta raíz de esta USB FAT está llena.");
            }
            // Ampliar la carpeta con un clúster nuevo a cero.
            byte[] bigger = new byte[data.length + clusterBytes];
            System.arraycopy(data, 0, bigger, 0, data.length);
            data = bigger;
            slot = findFreeSlots(data, needed);
            if (slot < 0) {
                throw new UsbFsException(
                        "No se pudo ampliar la carpeta en la USB.");
            }
        }
        int checksum = lfnChecksum(shortName);
        for (int i = 0; i < lfnCount; i++) {
            int o = (slot + i) * 32;
            java.util.Arrays.fill(data, o, o + 32, (byte) 0);
            int seq = lfnCount - i;
            data[o] = (byte) (i == 0 ? seq | 0x40 : seq);
            data[o + 11] = 0x0F;
            data[o + 12] = 0;
            data[o + 13] = (byte) checksum;
            String chunk = name.substring((seq - 1) * 13,
                    Math.min(name.length(), seq * 13));
            int[] ranges = {1, 11, 14, 26, 28, 32};
            int ci = 0;
            for (int r = 0; r < ranges.length; r += 2) {
                for (int j = ranges[r]; j < ranges[r + 1]; j += 2) {
                    int u;
                    if (ci < chunk.length()) u = chunk.charAt(ci);
                    else if (ci == chunk.length()) u = 0;
                    else u = 0xFFFF;
                    Le.p16(data, o + j, u);
                    ci++;
                }
            }
        }
        int o = (slot + lfnCount) * 32;
        java.util.Arrays.fill(data, o, o + 32, (byte) 0);
        System.arraycopy(shortName, 0, data, o, 11);
        data[o + 11] = (byte) attr;
        int[] dos = msToDos(System.currentTimeMillis());
        Le.p16(data, o + 14, dos[1]);
        Le.p16(data, o + 16, dos[0]);
        Le.p16(data, o + 18, dos[0]);
        Le.p16(data, o + 20, (int) (firstCluster >> 16));
        Le.p16(data, o + 22, dos[1]);
        Le.p16(data, o + 24, dos[0]);
        Le.p16(data, o + 26, (int) (firstCluster & 0xFFFF));
        Le.p32(data, o + 28, size);
        writeDirBytes(dirCluster, data);
    }

    private String shortDisplay(byte[] shortName) {
        String base = Le.ascii(shortName, 0, 8).trim();
        String ext = Le.ascii(shortName, 8, 3).trim();
        return ext.isEmpty() ? base : base + "." + ext;
    }

    private int findFreeSlots(byte[] data, int needed) {
        int run = 0;
        int slots = data.length / 32;
        for (int i = 0; i < slots; i++) {
            int first = data[i * 32] & 0xFF;
            if (first == 0x00 || first == 0xE5) {
                run++;
                if (run >= needed) return i - needed + 1;
            } else {
                run = 0;
            }
        }
        return -1;
    }

    private void removeEntry(long dirCluster, RawEntry entry)
            throws IOException {
        byte[] data = readDirBytes(dirCluster);
        int start = entry.slot - (entry.slotCount - 1);
        for (int i = start; i <= entry.slot; i++) {
            data[i * 32] = (byte) 0xE5;
        }
        writeDirBytes(dirCluster, data);
    }

    private void updateEntry(long dirCluster, RawEntry entry,
                             long firstCluster, long size)
            throws IOException {
        byte[] data = readDirBytes(dirCluster);
        int o = entry.slot * 32;
        Le.p16(data, o + 20, (int) (firstCluster >> 16));
        Le.p16(data, o + 26, (int) (firstCluster & 0xFFFF));
        Le.p32(data, o + 28, size);
        int[] dos = msToDos(System.currentTimeMillis());
        Le.p16(data, o + 22, dos[1]);
        Le.p16(data, o + 24, dos[0]);
        Le.p16(data, o + 18, dos[0]);
        writeDirBytes(dirCluster, data);
    }

    @Override public synchronized long writeFile(String path, InputStream in,
            long size, Progress progress) throws IOException {
        String parent = Paths.parent(path);
        String name = Paths.name(path);
        Paths.checkName(name);
        if (fatType != 32 && size > 0xFFFFFFFFL) {
            throw new UsbFsException(
                    "FAT32 no admite archivos de más de 4 GB. "
                    + "Para archivos grandes usa la memoria exFAT o NTFS.");
        }
        long parentCluster = dirClusterOf(parent);
        RawEntry existing = null;
        for (RawEntry e : readDir(parentCluster)) {
            if (e.name.equalsIgnoreCase(name)) { existing = e; break; }
        }
        if (existing != null && (existing.attr & 0x10) != 0) {
            throw new UsbFsException(
                    "Ya existe una carpeta llamada «" + name + "» en la USB.");
        }
        // Escribir primero la cadena nueva: si algo falla o se
        // cancela, el archivo anterior queda intacto.
        long first = 0;
        long prev = 0;
        long written = 0;
        byte[] buf = new byte[clusterBytes];
        try {
            while (true) {
                int filled = 0;
                while (filled < clusterBytes) {
                    int n = in.read(buf, filled, clusterBytes - filled);
                    if (n < 0) break;
                    filled += n;
                }
                if (filled == 0) break;
                if (progress != null && progress.isCancelled()) {
                    throw new UsbFsException("cancelado");
                }
                long cluster = allocCluster();
                if (first == 0) first = cluster;
                if (prev != 0) fatSet(prev, cluster);
                prev = cluster;
                if (filled < clusterBytes) {
                    java.util.Arrays.fill(buf, filled, clusterBytes, (byte) 0);
                }
                writeCluster(cluster, buf);
                written += filled;
                if (progress != null) progress.onProgress(written, size);
                if (written > 0xFFFFFFFFL) {
                    throw new UsbFsException(
                            "FAT32 no admite archivos de más de 4 GB.");
                }
            }
        } catch (IOException e) {
            if (first != 0) {
                try { freeChain(first); flushFat(); } catch (IOException ignored) {}
            }
            throw e;
        }
        if (existing != null) {
            long oldFirst = existing.firstCluster;
            updateEntry(parentCluster, existing, first, written);
            if (oldFirst >= 2) freeChain(oldFirst);
        } else {
            try {
                createEntry(parentCluster, name, 0x20, first, written);
            } catch (IOException e) {
                if (first != 0) freeChain(first);
                throw e;
            }
        }
        flushFat();
        dev.sync();
        return written;
    }

    private long dirClusterOf(String path) throws IOException {
        if (Paths.parts(path).length == 0) return rootCluster;
        Resolved r = resolve(path);
        if ((r.entry.attr & 0x10) == 0) {
            throw new UsbFsException(
                    "«" + Paths.name(path) + "» no es una carpeta.");
        }
        return r.entry.firstCluster;
    }

    @Override public synchronized void mkdir(String path) throws IOException {
        String parent = Paths.parent(path);
        String name = Paths.name(path);
        Paths.checkName(name);
        long parentCluster = dirClusterOf(parent);
        long cluster = allocCluster();
        byte[] data = new byte[clusterBytes];
        int[] dos = msToDos(System.currentTimeMillis());
        // Entradas . y ..
        writeDot(data, 0, ".", cluster, dos);
        long dotDot = parentCluster == rootCluster && fatType == 32
                ? 0 : parentCluster;
        writeDot(data, 32, "..", dotDot, dos);
        writeCluster(cluster, data);
        try {
            createEntry(parentCluster, name, 0x10, cluster, 0);
        } catch (IOException e) {
            freeChain(cluster);
            flushFat();
            throw e;
        }
        flushFat();
        dev.sync();
    }

    private void writeDot(byte[] data, int o, String name, long cluster,
                          int[] dos) {
        java.util.Arrays.fill(data, o, o + 32, (byte) ' ');
        byte[] n = name.getBytes(java.nio.charset.StandardCharsets.US_ASCII);
        System.arraycopy(n, 0, data, o, n.length);
        data[o + 11] = 0x10;
        Le.p16(data, o + 14, dos[1]);
        Le.p16(data, o + 16, dos[0]);
        Le.p16(data, o + 18, dos[0]);
        Le.p16(data, o + 20, (int) (cluster >> 16));
        Le.p16(data, o + 22, dos[1]);
        Le.p16(data, o + 24, dos[0]);
        Le.p16(data, o + 26, (int) (cluster & 0xFFFF));
        Le.p32(data, o + 28, 0);
    }

    @Override public synchronized void rename(String from, String to)
            throws IOException {
        Resolved r = resolve(from);
        String destParent = Paths.parent(to);
        String destName = Paths.name(to);
        Paths.checkName(destName);
        long destCluster = dirClusterOf(destParent);
        // No mover una carpeta dentro de sí misma.
        if ((r.entry.attr & 0x10) != 0) {
            String[] fp = Paths.parts(from);
            String[] tp = Paths.parts(to);
            if (tp.length > fp.length) {
                boolean inside = true;
                for (int i = 0; i < fp.length; i++) {
                    if (!fp[i].equalsIgnoreCase(tp[i])) inside = false;
                }
                if (inside) {
                    throw new UsbFsException(
                            "No se puede mover una carpeta dentro de sí misma.");
                }
            }
        }
        createEntry(destCluster, destName, r.entry.attr,
                r.entry.firstCluster, r.entry.size);
        // Releer la entrada origen: crear la destino pudo ampliar
        // la misma carpeta y mover los índices.
        Resolved again = resolve(from);
        removeEntry(again.parentCluster, again.entry);
        // Si es carpeta, su «..» apunta al nuevo padre.
        if ((r.entry.attr & 0x10) != 0 && r.entry.firstCluster >= 2) {
            byte[] data = readDirBytes(r.entry.firstCluster);
            if (data.length >= 64 && data[32] == '.') {
                long dotDot = destCluster == rootCluster && fatType == 32
                        ? 0 : destCluster;
                Le.p16(data, 32 + 20, (int) (dotDot >> 16));
                Le.p16(data, 32 + 26, (int) (dotDot & 0xFFFF));
                writeDirBytes(r.entry.firstCluster, data);
            }
        }
        flushFat();
        dev.sync();
    }

    @Override public synchronized void delete(String path) throws IOException {
        Resolved r = resolve(path);
        deleteRecursive(r.entry);
        Resolved again = resolve(path);
        removeEntry(again.parentCluster, again.entry);
        flushFat();
        dev.sync();
    }

    private void deleteRecursive(RawEntry entry) throws IOException {
        if ((entry.attr & 0x10) != 0) {
            for (RawEntry child : readDir(entry.firstCluster)) {
                if ((child.attr & 0x08) != 0) continue;
                deleteRecursive(child);
            }
        }
        if (entry.firstCluster >= 2) freeChain(entry.firstCluster);
    }

    @Override public synchronized void sync() throws IOException {
        flushFat();
        updateFsInfo();
        dev.sync();
    }

    private void updateFsInfo() {
        if (fatType != 32) return;
        try {
            byte[] bs = dev.read(0, 1);
            int fsInfoSector = Le.u16(bs, 48);
            if (fsInfoSector == 0 || fsInfoSector == 0xFFFF) return;
            byte[] info = dev.read(fsInfoSector, 1);
            if (Le.u32(info, 0) != 0x41615252L
                    || Le.u32(info, 484) != 0x61417272L) return;
            long free = freeBytes() / clusterBytes;
            Le.p32(info, 488, free);
            Le.p32(info, 492, allocHint);
            dev.write(fsInfoSector, info);
            // Copia de respaldo del sector de arranque (sector 6).
            dev.write(fsInfoSector + 6, info);
        } catch (IOException ignored) {}
    }

    @Override public void close() {
        try { sync(); } catch (IOException ignored) {}
    }
}
