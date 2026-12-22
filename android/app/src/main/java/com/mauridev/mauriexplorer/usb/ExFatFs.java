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
 * exFAT con lectura y escritura (v2.0.31), incluidos archivos
 * de más de 4 GB. La USB se lee directamente por el puerto,
 * monte o no Android la unidad. Creado por Mauricio Flores.
 */
public final class ExFatFs implements UsbFs {
    private final BlockDevice dev;
    private final int sectorSize;
    private final int sectorsPerCluster;
    private final int clusterBytes;
    private final long fatOffset;
    private final long fatLength;
    private final long heapOffset;
    private final long clusterCount;
    private final long rootCluster;
    private final int numFats;
    private long bitmapCluster;
    private long bitmapLength;
    private byte[] bitmap;
    private boolean bitmapDirty;
    private char[] upcase;
    private String volumeLabel = "";
    private long allocHint = 2;
    private boolean dirtyFlagSet;

    private final Map<Long, byte[]> fatCache = new HashMap<>();
    private final java.util.Set<Long> fatDirty = new java.util.HashSet<>();

    public ExFatFs(BlockDevice dev) throws IOException {
        this.dev = dev;
        byte[] bs = dev.read(0, 1);
        if (!"EXFAT   ".equals(Le.ascii(bs, 3, 8))) {
            throw new UsbFsException("Esta partición no es exFAT.");
        }
        int bpsShift = bs[108] & 0xFF;
        int spcShift = bs[109] & 0xFF;
        sectorSize = 1 << bpsShift;
        if (sectorSize != dev.sectorSize()) {
            throw new UsbFsException(
                    "La unidad exFAT usa sectores de " + sectorSize
                    + " bytes y el puerto los entrega de "
                    + dev.sectorSize() + "; no se puede abrir con seguridad.");
        }
        sectorsPerCluster = 1 << spcShift;
        clusterBytes = sectorSize * sectorsPerCluster;
        fatOffset = Le.u32(bs, 80);
        fatLength = Le.u32(bs, 84);
        heapOffset = Le.u32(bs, 88);
        clusterCount = Le.u32(bs, 92);
        rootCluster = Le.u32(bs, 96);
        numFats = Math.max(1, bs[110] & 0xFF);
        if (clusterCount == 0 || rootCluster < 2) {
            throw new UsbFsException(
                    "La tabla exFAT de esta unidad no es válida o está dañada.");
        }
        readRootMeta();
    }

    private void readRootMeta() throws IOException {
        byte[] root = readDirBytes(rootCluster, false, 0);
        for (int o = 0; o + 32 <= root.length; o += 32) {
            int type = root[o] & 0xFF;
            if (type == 0x00) break;
            if (type == 0x81) {
                bitmapCluster = Le.u32(root, o + 20);
                bitmapLength = Le.u64(root, o + 24);
            } else if (type == 0x82) {
                long first = Le.u32(root, o + 20);
                long len = Le.u64(root, o + 24);
                byte[] table = readChainBytes(first, false, len);
                upcase = new char[65536];
                for (int i = 0; i < 65536; i++) upcase[i] = (char) i;
                // Tabla comprimida: 0xFFFF = salto de N caracteres.
                int idx = 0;
                for (int i = 0; i + 2 <= table.length && idx < 65536; i += 2) {
                    int v = Le.u16(table, i);
                    if (v == 0xFFFF) {
                        i += 2;
                        if (i + 2 > table.length) break;
                        idx += Le.u16(table, i);
                    } else {
                        upcase[idx++] = (char) v;
                    }
                }
            } else if (type == 0x83) {
                int chars = root[o + 1] & 0xFF;
                volumeLabel = Le.utf16(root, o + 2, Math.min(chars, 11)).trim();
            }
        }
        if (bitmapCluster < 2) {
            throw new UsbFsException(
                    "A esta unidad exFAT le falta el mapa de espacio libre; "
                    + "puede estar dañada.");
        }
        bitmap = readChainBytes(bitmapCluster, false, bitmapLength);
        long needed = (clusterCount + 7) / 8;
        if (bitmap.length < needed) {
            bitmap = java.util.Arrays.copyOf(bitmap, (int) needed);
        }
    }

    @Override public String kind() { return "exfat"; }
    @Override public boolean writable() { return true; }
    @Override public String label() { return volumeLabel; }
    @Override public long totalBytes() { return clusterCount * clusterBytes; }

    @Override public synchronized long freeBytes() {
        long free = 0;
        for (long c = 0; c < clusterCount; c++) {
            if (!bitmapGet(c + 2)) free++;
        }
        return free * clusterBytes;
    }

    // ── Clústeres, FAT y mapa de bits ──────────────────────────

    private long clusterLba(long cluster) {
        return heapOffset + (cluster - 2) * sectorsPerCluster;
    }

    private byte[] readCluster(long cluster) throws IOException {
        return dev.read(clusterLba(cluster), sectorsPerCluster);
    }

    private void writeCluster(long cluster, byte[] data) throws IOException {
        dev.write(clusterLba(cluster), data);
    }

    private byte[] fatSector(long si) throws IOException {
        byte[] s = fatCache.get(si);
        if (s == null) {
            if (fatCache.size() > 512) flushFat();
            s = dev.read(fatOffset + si, 1);
            fatCache.put(si, s);
        }
        return s;
    }

    private long fatGet(long cluster) throws IOException {
        long off = cluster * 4;
        byte[] s = fatSector(off / sectorSize);
        return Le.u32(s, (int) (off % sectorSize));
    }

    private void fatSet(long cluster, long value) throws IOException {
        long off = cluster * 4;
        long si = off / sectorSize;
        byte[] s = fatSector(si);
        Le.p32(s, (int) (off % sectorSize), value);
        fatDirty.add(si);
    }

    private void flushFat() throws IOException {
        for (long si : fatDirty) {
            byte[] s = fatCache.get(si);
            if (s == null) continue;
            for (int f = 0; f < numFats; f++) {
                dev.write(fatOffset + (long) f * fatLength + si, s);
            }
        }
        fatDirty.clear();
        fatCache.clear();
    }

    private boolean bitmapGet(long cluster) {
        long bit = cluster - 2;
        int idx = (int) (bit / 8);
        if (idx < 0 || idx >= bitmap.length) return true;
        return (bitmap[idx] & (1 << (bit % 8))) != 0;
    }

    private void bitmapSet(long cluster, boolean used) {
        long bit = cluster - 2;
        int idx = (int) (bit / 8);
        if (idx < 0 || idx >= bitmap.length) return;
        if (used) bitmap[idx] |= (byte) (1 << (bit % 8));
        else bitmap[idx] &= (byte) ~(1 << (bit % 8));
        bitmapDirty = true;
    }

    private void flushBitmap() throws IOException {
        if (!bitmapDirty) return;
        writeChainBytes(bitmapCluster, bitmap);
        bitmapDirty = false;
    }

    private long allocCluster() throws IOException {
        for (long scanned = 0; scanned < clusterCount; scanned++) {
            long c = allocHint + scanned;
            if (c >= clusterCount + 2) c -= clusterCount;
            if (c < 2) continue;
            if (!bitmapGet(c)) {
                bitmapSet(c, true);
                fatSet(c, 0xFFFFFFFFL);
                allocHint = c + 1;
                if (allocHint >= clusterCount + 2) allocHint = 2;
                return c;
            }
        }
        throw new UsbFsException("La USB está llena: no queda espacio libre.");
    }

    private List<Long> chain(long first, boolean noFatChain, long sizeBytes)
            throws IOException {
        List<Long> out = new ArrayList<>();
        if (first < 2) return out;
        if (noFatChain) {
            long n = (sizeBytes + clusterBytes - 1) / clusterBytes;
            for (long i = 0; i < n; i++) out.add(first + i);
            return out;
        }
        long c = first;
        while (c >= 2 && c < 0xFFFFFFF8L && out.size() <= clusterCount + 2) {
            out.add(c);
            c = fatGet(c);
        }
        return out;
    }

    private void freeChain(long first, boolean noFatChain, long sizeBytes)
            throws IOException {
        for (long c : chain(first, noFatChain, sizeBytes)) {
            bitmapSet(c, false);
            if (!noFatChain) fatSet(c, 0);
        }
    }

    private byte[] readChainBytes(long first, boolean noFatChain, long len)
            throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        for (long c : chain(first, noFatChain,
                len > 0 ? len : Long.MAX_VALUE / 2)) {
            byte[] data = readCluster(c);
            out.write(data, 0, data.length);
            if (len > 0 && out.size() >= len) break;
        }
        byte[] all = out.toByteArray();
        if (len > 0 && all.length > len) {
            return java.util.Arrays.copyOf(all, (int) len);
        }
        return all;
    }

    private void writeChainBytes(long first, byte[] data) throws IOException {
        List<Long> clusters = chain(first, false, data.length);
        for (int i = 0; i < clusters.size(); i++) {
            byte[] chunk = new byte[clusterBytes];
            int from = i * clusterBytes;
            int len = Math.min(clusterBytes, data.length - from);
            if (len > 0) System.arraycopy(data, from, chunk, 0, len);
            writeCluster(clusters.get(i), chunk);
        }
    }

    // ── Directorios ────────────────────────────────────────────

    private static final class RawEntry {
        String name;
        boolean dir;
        long size;
        long firstCluster;
        boolean noFatChain;
        long modifiedMs;
        int slot;
        int slotCount;
    }

    private byte[] readDirBytes(long dirCluster, boolean noFatChain, long size)
            throws IOException {
        return readChainBytes(dirCluster, noFatChain, size);
    }

    private List<RawEntry> parseDir(byte[] data) {
        List<RawEntry> out = new ArrayList<>();
        int slots = data.length / 32;
        for (int i = 0; i < slots; i++) {
            int o = i * 32;
            int type = data[o] & 0xFF;
            if (type == 0x00) break;
            if (type != 0x85) continue;
            int secondary = data[o + 1] & 0xFF;
            if (i + secondary >= slots + 1) break;
            RawEntry e = new RawEntry();
            e.slot = i;
            e.slotCount = secondary + 1;
            int attr = Le.u16(data, o + 4);
            e.dir = (attr & 0x10) != 0;
            e.modifiedMs = exfatToMs(Le.u32(data, o + 12));
            StringBuilder name = new StringBuilder();
            for (int s = 1; s <= secondary; s++) {
                int so = (i + s) * 32;
                if (so + 32 > data.length) break;
                int st = data[so] & 0xFF;
                if (st == 0xC0) {
                    int flags = data[so + 1] & 0xFF;
                    e.noFatChain = (flags & 0x02) != 0;
                    e.firstCluster = Le.u32(data, so + 20);
                    e.size = Le.u64(data, so + 24);
                } else if (st == 0xC1) {
                    for (int j = 0; j < 15; j++) {
                        int u = Le.u16(data, so + 2 + j * 2);
                        if (u == 0) break;
                        name.append((char) u);
                    }
                }
            }
            e.name = name.toString();
            if (!e.name.isEmpty()) out.add(e);
            i += secondary;
        }
        return out;
    }

    private static long exfatToMs(long ts) {
        if (ts == 0) return 0;
        Calendar cal = Calendar.getInstance();
        cal.set(Calendar.YEAR, 1980 + (int) ((ts >> 25) & 0x7F));
        cal.set(Calendar.MONTH, Math.max(0, (int) ((ts >> 21) & 0x0F) - 1));
        cal.set(Calendar.DAY_OF_MONTH, Math.max(1, (int) ((ts >> 16) & 0x1F)));
        cal.set(Calendar.HOUR_OF_DAY, (int) ((ts >> 11) & 0x1F));
        cal.set(Calendar.MINUTE, (int) ((ts >> 5) & 0x3F));
        cal.set(Calendar.SECOND, (int) (ts & 0x1F) * 2);
        cal.set(Calendar.MILLISECOND, 0);
        return cal.getTimeInMillis();
    }

    private static long msToExfat(long ms) {
        Calendar cal = Calendar.getInstance();
        cal.setTimeInMillis(ms <= 0 ? System.currentTimeMillis() : ms);
        int year = Math.max(1980, cal.get(Calendar.YEAR));
        return ((long) (year - 1980) << 25)
                | ((long) (cal.get(Calendar.MONTH) + 1) << 21)
                | ((long) cal.get(Calendar.DAY_OF_MONTH) << 16)
                | ((long) cal.get(Calendar.HOUR_OF_DAY) << 11)
                | ((long) cal.get(Calendar.MINUTE) << 5)
                | (cal.get(Calendar.SECOND) / 2);
    }

    private static final class DirRef {
        long cluster;
        boolean noFatChain;
        long size;
        RawEntry entry;       // entrada de esta carpeta en su padre
        DirRef parent;        // carpeta padre (null en raíz)
    }

    private DirRef rootRef() {
        DirRef r = new DirRef();
        r.cluster = rootCluster;
        r.noFatChain = false;
        r.size = 0;
        return r;
    }

    private DirRef resolveDir(String path) throws IOException {
        DirRef current = rootRef();
        for (String part : Paths.parts(path)) {
            RawEntry found = null;
            for (RawEntry e : parseDir(readDirBytes(current.cluster,
                    current.noFatChain, current.size))) {
                if (e.name.equalsIgnoreCase(part)) { found = e; break; }
            }
            if (found == null) {
                throw new UsbFsException(
                        "No se encuentra «" + part + "» en la USB.");
            }
            if (!found.dir) {
                throw new UsbFsException("«" + part + "» no es una carpeta.");
            }
            DirRef next = new DirRef();
            next.cluster = found.firstCluster;
            next.noFatChain = found.noFatChain;
            next.size = found.size;
            next.entry = found;
            next.parent = current;
            current = next;
        }
        return current;
    }

    private RawEntry findEntry(DirRef dir, String name) throws IOException {
        for (RawEntry e : parseDir(readDirBytes(dir.cluster,
                dir.noFatChain, dir.size))) {
            if (e.name.equalsIgnoreCase(name)) return e;
        }
        return null;
    }

    @Override public synchronized List<Entry> list(String path)
            throws IOException {
        DirRef dir = resolveDir(path);
        List<Entry> out = new ArrayList<>();
        for (RawEntry e : parseDir(readDirBytes(dir.cluster,
                dir.noFatChain, dir.size))) {
            out.add(new Entry(e.name, e.dir, e.dir ? 0 : e.size,
                    e.modifiedMs));
        }
        return out;
    }

    @Override public synchronized InputStream openRead(String path)
            throws IOException {
        DirRef parent = resolveDir(Paths.parent(path));
        RawEntry e = findEntry(parent, Paths.name(path));
        if (e == null) {
            throw new UsbFsException(
                    "No se encuentra «" + Paths.name(path) + "» en la USB.");
        }
        if (e.dir) {
            throw new UsbFsException(
                    "«" + Paths.name(path) + "» es una carpeta, no un archivo.");
        }
        final List<Long> clusters = chain(e.firstCluster, e.noFatChain, e.size);
        final long size = e.size;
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
                    synchronized (ExFatFs.this) {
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

    private int nameHash(String name) {
        int hash = 0;
        for (int i = 0; i < name.length(); i++) {
            char c = name.charAt(i);
            char up = upcase != null ? upcase[c] : Character.toUpperCase(c);
            hash = (((hash << 15) | (hash >> 1)) + up) & 0xFFFF;
        }
        return hash;
    }

    private static int entrySetChecksum(byte[] data, int slot, int slots) {
        int checksum = 0;
        for (int i = 0; i < slots * 32; i++) {
            int o = slot * 32 + i;
            if (i == 2 || i == 3) continue;
            checksum = (((checksum << 15) | (checksum >> 1))
                    + (data[o] & 0xFF)) & 0xFFFF;
        }
        return checksum;
    }

    private int findFreeSlots(byte[] data, int needed) {
        int run = 0;
        int slots = data.length / 32;
        for (int i = 0; i < slots; i++) {
            int type = data[i * 32] & 0xFF;
            if ((type & 0x80) == 0) {
                run++;
                if (run >= needed) return i - needed + 1;
            } else {
                run = 0;
            }
        }
        return -1;
    }

    /**
     * Crea el conjunto de entradas de un archivo/carpeta. Si la
     * carpeta está llena se amplía su cadena (o su tramo
     * contiguo si el siguiente clúster está libre).
     */
    private void createEntry(DirRef dir, String name, boolean isDir,
                             long firstCluster, long size, boolean noFatChain,
                             int replaceSlot) throws IOException {
        Paths.checkName(name);
        byte[] data = readDirBytes(dir.cluster, dir.noFatChain, dir.size);
        for (RawEntry e : parseDir(data)) {
            if (e.slot != replaceSlot && e.name.equalsIgnoreCase(name)) {
                throw new UsbFsException(
                        "Ya existe «" + name + "» en esa carpeta de la USB.");
            }
        }
        int nameEntries = (name.length() + 14) / 15;
        int needed = 2 + nameEntries;
        int slot = findFreeSlots(data, needed);
        if (slot < 0) {
            data = extendDir(dir, data);
            slot = findFreeSlots(data, needed);
            if (slot < 0) {
                throw new UsbFsException(
                        "No se pudo ampliar la carpeta en la USB.");
            }
        }
        long now = msToExfat(System.currentTimeMillis());
        int o = slot * 32;
        java.util.Arrays.fill(data, o, o + needed * 32, (byte) 0);
        data[o] = (byte) 0x85;
        data[o + 1] = (byte) (needed - 1);
        Le.p16(data, o + 4, isDir ? 0x10 : 0x20);
        Le.p32(data, o + 8, now);
        Le.p32(data, o + 12, now);
        Le.p32(data, o + 16, now);
        int so = o + 32;
        data[so] = (byte) 0xC0;
        data[so + 1] = (byte) (0x01 | (noFatChain ? 0x02 : 0));
        data[so + 3] = (byte) name.length();
        Le.p16(data, so + 4, nameHash(name));
        Le.p64(data, so + 8, size);
        Le.p32(data, so + 20, firstCluster);
        Le.p64(data, so + 24, size);
        for (int i = 0; i < nameEntries; i++) {
            int no = o + (2 + i) * 32;
            data[no] = (byte) 0xC1;
            String chunk = name.substring(i * 15,
                    Math.min(name.length(), (i + 1) * 15));
            Le.putUtf16(data, no + 2, chunk);
        }
        int checksum = entrySetChecksum(data, slot, needed);
        data[o + 2] = (byte) checksum;
        data[o + 3] = (byte) (checksum >> 8);
        writeDirBytes(dir, data);
    }

    private byte[] extendDir(DirRef dir, byte[] data) throws IOException {
        byte[] bigger = new byte[data.length + clusterBytes];
        System.arraycopy(data, 0, bigger, 0, data.length);
        if (dir.noFatChain) {
            long clustersNow = data.length / clusterBytes;
            long next = dir.cluster + clustersNow;
            if (next >= clusterCount + 2 || bitmapGet(next)) {
                throw new UsbFsException(
                        "Esta carpeta de la USB no se puede ampliar "
                        + "sin reorganizarla. Crea una carpeta nueva "
                        + "y mueve ahí los archivos.");
            }
            bitmapSet(next, true);
            writeCluster(next, new byte[clusterBytes]);
            dir.size = bigger.length;
            updateDirEntryInParent(dir);
        } else {
            List<Long> clusters = chain(dir.cluster, false, data.length);
            long nc = allocCluster();
            if (!clusters.isEmpty()) {
                fatSet(clusters.get(clusters.size() - 1), nc);
            }
            writeCluster(nc, new byte[clusterBytes]);
            dir.size = bigger.length;
            if (dir.entry != null) updateDirEntryInParent(dir);
        }
        return bigger;
    }

    /** Actualiza tamaño/clúster de una carpeta en su padre. */
    private void updateDirEntryInParent(DirRef dir) throws IOException {
        if (dir.parent == null || dir.entry == null) return;
        byte[] parentData = readDirBytes(dir.parent.cluster,
                dir.parent.noFatChain, dir.parent.size);
        // Releer la entrada por nombre: los índices pudieron moverse.
        RawEntry current = null;
        for (RawEntry e : parseDir(parentData)) {
            if (e.name.equalsIgnoreCase(dir.entry.name)) { current = e; break; }
        }
        if (current == null) return;
        int so = (current.slot + 1) * 32;
        Le.p64(parentData, so + 8, dir.size);
        Le.p64(parentData, so + 24, dir.size);
        Le.p32(parentData, so + 20, dir.cluster);
        int checksum = entrySetChecksum(parentData, current.slot,
                current.slotCount);
        parentData[current.slot * 32 + 2] = (byte) checksum;
        parentData[current.slot * 32 + 3] = (byte) (checksum >> 8);
        writeDirBytes(dir.parent, parentData);
        dir.entry = current;
    }

    private void writeDirBytes(DirRef dir, byte[] data) throws IOException {
        List<Long> clusters = chain(dir.cluster, dir.noFatChain, data.length);
        int needed = (data.length + clusterBytes - 1) / clusterBytes;
        while (clusters.size() < needed && !dir.noFatChain) {
            long nc = allocCluster();
            if (!clusters.isEmpty()) {
                fatSet(clusters.get(clusters.size() - 1), nc);
            }
            clusters.add(nc);
        }
        for (int i = 0; i < Math.min(clusters.size(), needed); i++) {
            byte[] chunk = new byte[clusterBytes];
            int from = i * clusterBytes;
            int len = Math.min(clusterBytes, data.length - from);
            if (len > 0) System.arraycopy(data, from, chunk, 0, len);
            writeCluster(clusters.get(i), chunk);
        }
        if (dir.size != 0 && dir.size != data.length) {
            dir.size = data.length;
            updateDirEntryInParent(dir);
        }
    }

    private void removeEntry(DirRef dir, RawEntry entry) throws IOException {
        byte[] data = readDirBytes(dir.cluster, dir.noFatChain, dir.size);
        RawEntry current = null;
        for (RawEntry e : parseDir(data)) {
            if (e.name.equalsIgnoreCase(entry.name)
                    && e.firstCluster == entry.firstCluster) {
                current = e;
                break;
            }
        }
        if (current == null) return;
        for (int i = 0; i < current.slotCount; i++) {
            int o = (current.slot + i) * 32;
            data[o] = (byte) (data[o] & 0x7F);
        }
        writeDirBytes(dir, data);
    }

    private void markDirty(boolean dirty) {
        try {
            byte[] bs = dev.read(0, 1);
            int flags = Le.u16(bs, 106);
            int next = dirty ? flags | 0x0002 : flags & ~0x0002;
            if (next == flags) { dirtyFlagSet = dirty; return; }
            Le.p16(bs, 106, next);
            dev.write(0, bs);
            dev.write(12, bs); // sector de arranque de respaldo
            dirtyFlagSet = dirty;
        } catch (IOException ignored) {}
    }

    private void flushAll() throws IOException {
        flushFat();
        flushBitmap();
        dev.sync();
    }

    @Override public synchronized long writeFile(String path, InputStream in,
            long size, Progress progress) throws IOException {
        DirRef parent = resolveDir(Paths.parent(path));
        String name = Paths.name(path);
        Paths.checkName(name);
        RawEntry existing = findEntry(parent, name);
        if (existing != null && existing.dir) {
            throw new UsbFsException(
                    "Ya existe una carpeta llamada «" + name + "» en la USB.");
        }
        markDirty(true);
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
            }
        } catch (IOException e) {
            if (first != 0) {
                try {
                    freeChain(first, false, written);
                    flushAll();
                } catch (IOException ignored) {}
            }
            throw e;
        }
        try {
            createEntry(parent, name, false, first, written, false,
                    existing != null ? existing.slot : -1);
        } catch (IOException e) {
            if (first != 0) freeChain(first, false, written);
            flushAll();
            throw e;
        }
        if (existing != null) {
            removeEntry(parent, existing);
            if (existing.firstCluster >= 2) {
                freeChain(existing.firstCluster, existing.noFatChain,
                        existing.size);
            }
        }
        flushAll();
        return written;
    }

    @Override public synchronized void mkdir(String path) throws IOException {
        DirRef parent = resolveDir(Paths.parent(path));
        String name = Paths.name(path);
        Paths.checkName(name);
        markDirty(true);
        long cluster = allocCluster();
        writeCluster(cluster, new byte[clusterBytes]);
        try {
            createEntry(parent, name, true, cluster, clusterBytes, false, -1);
        } catch (IOException e) {
            freeChain(cluster, false, clusterBytes);
            flushAll();
            throw e;
        }
        flushAll();
    }

    @Override public synchronized void rename(String from, String to)
            throws IOException {
        DirRef srcParent = resolveDir(Paths.parent(from));
        RawEntry entry = findEntry(srcParent, Paths.name(from));
        if (entry == null) {
            throw new UsbFsException(
                    "No se encuentra «" + Paths.name(from) + "» en la USB.");
        }
        DirRef destParent = resolveDir(Paths.parent(to));
        String destName = Paths.name(to);
        Paths.checkName(destName);
        if (entry.dir) {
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
        markDirty(true);
        createEntry(destParent, destName, entry.dir, entry.firstCluster,
                entry.size, entry.noFatChain, -1);
        removeEntry(srcParent, entry);
        flushAll();
    }

    @Override public synchronized void delete(String path) throws IOException {
        DirRef parent = resolveDir(Paths.parent(path));
        RawEntry entry = findEntry(parent, Paths.name(path));
        if (entry == null) {
            throw new UsbFsException(
                    "No se encuentra «" + Paths.name(path) + "» en la USB.");
        }
        markDirty(true);
        deleteRecursive(entry);
        removeEntry(parent, entry);
        flushAll();
    }

    private void deleteRecursive(RawEntry entry) throws IOException {
        if (entry.dir) {
            byte[] data = readDirBytes(entry.firstCluster,
                    entry.noFatChain, entry.size);
            for (RawEntry child : parseDir(data)) {
                deleteRecursive(child);
            }
        }
        if (entry.firstCluster >= 2) {
            freeChain(entry.firstCluster, entry.noFatChain, entry.size);
        }
    }

    @Override public synchronized void sync() throws IOException {
        flushAll();
        if (dirtyFlagSet) markDirty(false);
        dev.sync();
    }

    @Override public void close() {
        try { sync(); } catch (IOException ignored) {}
    }
}
