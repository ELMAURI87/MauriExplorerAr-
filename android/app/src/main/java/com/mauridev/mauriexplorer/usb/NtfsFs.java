package com.mauridev.mauriexplorer.usb;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Comparator;
import java.util.List;

/**
 * NTFS con lectura y escritura (v2.0.31): la memoria NTFS de
 * Mauricio se abre directamente por el puerto aunque Android no
 * la monte, sin formatear. Ver, abrir, copiar al teléfono y
 * copiar/mover hacia la USB, crear carpeta, renombrar y borrar,
 * incluidos archivos de más de 4 GB.
 *
 * Escritura propia y conservadora: se asignan clústeres con el
 * $Bitmap, registros con el mapa del $MFT y el índice de cada
 * carpeta tocada se reconstruye entero (raíz + bloques INDX),
 * en vez de parchear el árbol B a medias. El volumen se marca
 * «sucio» al escribir y limpio al cerrar, como hace Windows.
 * Archivos comprimidos/cifrados o con lista de atributos se
 * pueden copiar fuera pero no modificar: se dice, no se finge.
 * Creado por Mauricio Flores.
 */
public final class NtfsFs implements UsbFs {
    private final BlockDevice dev;
    private final int sectorSize;
    private final int clusterBytes;
    private final long totalSectors;
    private final long mftLcn;
    private final int recordSize;
    private final int indexBlockSize;
    private char[] upcase;
    private List<Run> mftRuns;
    private byte[] volumeBitmap;
    private boolean volumeBitmapDirty;
    private byte[] mftBitmap;
    private boolean mftBitmapDirty;
    private boolean dirtyFlagSet;
    private long allocHintCluster = 0;

    private static final int ATTR_STANDARD = 0x10;
    private static final int ATTR_LIST = 0x20;
    private static final int ATTR_FILE_NAME = 0x30;
    private static final int ATTR_VOLUME_NAME = 0x60;
    private static final int ATTR_VOLUME_INFO = 0x70;
    private static final int ATTR_DATA = 0x80;
    private static final int ATTR_INDEX_ROOT = 0x90;
    private static final int ATTR_INDEX_ALLOC = 0xA0;
    private static final int ATTR_BITMAP = 0xB0;
    private static final long ROOT_RECORD = 5;

    public NtfsFs(BlockDevice dev) throws IOException {
        this.dev = dev;
        byte[] bs = dev.read(0, 1);
        if (!"NTFS    ".equals(Le.ascii(bs, 3, 8))) {
            throw new UsbFsException("Esta partición no es NTFS.");
        }
        sectorSize = Le.u16(bs, 11);
        if (sectorSize != dev.sectorSize()) {
            throw new UsbFsException(
                    "La unidad NTFS usa sectores de " + sectorSize
                    + " bytes y el puerto los entrega de "
                    + dev.sectorSize() + "; no se puede abrir con seguridad.");
        }
        int spc = bs[13] & 0xFF;
        // En NTFS, sectores por clúster puede venir como potencia
        // negativa (0xF6 = 1024 bytes) en volúmenes grandes.
        clusterBytes = spc > 0x80 ? 1 << (256 - spc) : spc * sectorSize;
        totalSectors = Le.u64(bs, 40);
        mftLcn = Le.u64(bs, 48);
        int rec = bs[64];
        recordSize = rec < 0 ? 1 << (-rec) : rec * clusterBytes;
        int idx = bs[68];
        indexBlockSize = idx < 0 ? 1 << (-idx) : idx * clusterBytes;
        if (clusterBytes <= 0 || recordSize <= 0 || indexBlockSize <= 0) {
            throw new UsbFsException(
                    "La tabla NTFS de esta unidad no es válida o está dañada.");
        }
        loadMftRuns();
        loadUpcase();
    }

    @Override public String kind() { return "ntfs"; }
    @Override public boolean writable() { return true; }
    @Override public long totalBytes() { return totalSectors * sectorSize; }

    @Override public String label() throws IOException {
        try {
            byte[] rec = readRecord(3);
            Attr a = findAttr(rec, ATTR_VOLUME_NAME, null);
            if (a != null && !a.nonResident) {
                return Le.utf16(rec, a.valueOffset, a.valueLength / 2).trim();
            }
        } catch (IOException ignored) {}
        return "";
    }

    @Override public synchronized long freeBytes() throws IOException {
        ensureVolumeBitmap();
        long clusters = totalBytes() / clusterBytes;
        long free = 0;
        for (long c = 0; c < clusters; c++) {
            if (!bitGet(volumeBitmap, c)) free++;
        }
        return free * clusterBytes;
    }

    // ── Registros MFT ──────────────────────────────────────────

    private static final class Run {
        long vcn;
        long lcn; // -1 = hueco (sparse)
        long length;
    }

    private static final class Attr {
        int type;
        String name = "";
        boolean nonResident;
        int flags;
        int id;
        int offset;      // dentro del registro
        int length;      // total del atributo
        int valueOffset; // residente
        int valueLength;
        long lowestVcn;
        long highestVcn;
        long allocated;
        long dataSize;
        long initialized;
        int runlistOffset;
    }

    private void loadMftRuns() throws IOException {
        long lba = mftLcn * clusterBytes / sectorSize;
        int sectors = recordSize / sectorSize;
        byte[] rec = dev.read(lba, sectors);
        applyFixup(rec, "MFT");
        Attr data = findAttr(rec, ATTR_DATA, "");
        if (data == null) {
            throw new UsbFsException("No se encontró la tabla de archivos NTFS ($MFT).");
        }
        mftRuns = decodeRuns(rec, data);
    }

    private void loadUpcase() {
        upcase = new char[65536];
        for (int i = 0; i < 65536; i++) upcase[i] = Character.toUpperCase((char) i);
        try {
            byte[] rec = readRecord(10);
            Attr data = findAttr(rec, ATTR_DATA, "");
            if (data == null) return;
            byte[] table = readStream(rec, data, 0, 131072);
            for (int i = 0; i < 65536 && i * 2 + 2 <= table.length; i++) {
                upcase[i] = (char) Le.u16(table, i * 2);
            }
        } catch (IOException ignored) {}
    }

    private String up(String s) {
        StringBuilder sb = new StringBuilder(s.length());
        for (int i = 0; i < s.length(); i++) sb.append(upcase[s.charAt(i)]);
        return sb.toString();
    }

    private long recordOffsetInMft(long record) {
        return record * (long) recordSize;
    }

    private byte[] readRecordRaw(long record) throws IOException {
        long offset = recordOffsetInMft(record);
        return readViaRuns(mftRuns, offset, recordSize);
    }

    private byte[] readRecord(long record) throws IOException {
        byte[] rec = readRecordRaw(record);
        if (!"FILE".equals(Le.ascii(rec, 0, 4))) {
            throw new UsbFsException(
                    "Un registro de archivo NTFS está dañado (registro "
                    + record + ").");
        }
        applyFixup(rec, "registro " + record);
        return rec;
    }

    private void writeRecord(long record, byte[] rec) throws IOException {
        byte[] out = rec.clone();
        int usaOffset = Le.u16(out, 4);
        int usaCount = Le.u16(out, 6);
        int seq = (Le.u16(out, usaOffset) + 1) & 0xFFFF;
        if (seq == 0) seq = 1;
        Le.p16(out, usaOffset, seq);
        int sectors = recordSize / sectorSize;
        for (int i = 0; i < sectors && i + 1 < usaCount; i++) {
            int end = (i + 1) * sectorSize - 2;
            Le.p16(out, usaOffset + (i + 1) * 2, Le.u16(out, end));
            Le.p16(out, end, seq);
        }
        long offset = recordOffsetInMft(record);
        writeViaRuns(mftRuns, offset, out);
    }

    private void applyFixup(byte[] rec, String what) throws IOException {
        int usaOffset = Le.u16(rec, 4);
        int usaCount = Le.u16(rec, 6);
        if (usaOffset <= 0 || usaCount <= 1
                || usaOffset + usaCount * 2 > rec.length) {
            throw new UsbFsException(
                    "La estructura NTFS (" + what + ") está dañada.");
        }
        int seq = Le.u16(rec, usaOffset);
        int sectors = rec.length / sectorSize;
        for (int i = 0; i < sectors && i + 1 < usaCount; i++) {
            int end = (i + 1) * sectorSize - 2;
            if (Le.u16(rec, end) != seq) {
                throw new UsbFsException(
                        "La estructura NTFS (" + what
                        + ") no pasó su comprobación; la unidad puede "
                        + "estar dañada o haberse retirado al escribir.");
            }
            Le.p16(rec, end, Le.u16(rec, usaOffset + (i + 1) * 2));
        }
    }

    private List<Attr> attrs(byte[] rec) {
        List<Attr> out = new ArrayList<>();
        int o = Le.u16(rec, 20);
        int used = (int) Le.u32(rec, 24);
        while (o + 16 <= Math.min(used, rec.length)) {
            long type = Le.u32(rec, o);
            if (type == 0xFFFFFFFFL) break;
            int len = (int) Le.u32(rec, o + 4);
            if (len < 16 || o + len > rec.length) break;
            Attr a = new Attr();
            a.type = (int) type;
            a.length = len;
            a.offset = o;
            a.nonResident = rec[o + 8] != 0;
            int nameLen = rec[o + 9] & 0xFF;
            int nameOff = Le.u16(rec, o + 10);
            a.flags = Le.u16(rec, o + 12);
            a.id = Le.u16(rec, o + 14);
            if (nameLen > 0 && o + nameOff + nameLen * 2 <= rec.length) {
                a.name = Le.utf16(rec, o + nameOff, nameLen);
            }
            if (!a.nonResident) {
                a.valueLength = (int) Le.u32(rec, o + 16);
                a.valueOffset = o + Le.u16(rec, o + 20);
                a.dataSize = a.valueLength;
                a.initialized = a.valueLength;
            } else {
                a.lowestVcn = Le.u64(rec, o + 16);
                a.highestVcn = Le.u64(rec, o + 24);
                a.runlistOffset = o + Le.u16(rec, o + 32);
                a.allocated = Le.u64(rec, o + 40);
                a.dataSize = Le.u64(rec, o + 48);
                a.initialized = Le.u64(rec, o + 56);
            }
            out.add(a);
            o += len;
        }
        return out;
    }

    private Attr findAttr(byte[] rec, int type, String name) {
        for (Attr a : attrs(rec)) {
            if (a.type == type && (name == null || a.name.equals(name))) {
                return a;
            }
        }
        return null;
    }

    private boolean hasAttrList(byte[] rec) {
        return findAttr(rec, ATTR_LIST, null) != null;
    }

    private List<Run> decodeRuns(byte[] rec, Attr a) {
        List<Run> out = new ArrayList<>();
        int o = a.runlistOffset;
        long vcn = a.lowestVcn;
        long lcn = 0;
        while (o < a.offset + a.length) {
            int header = rec[o++] & 0xFF;
            if (header == 0) break;
            int lenBytes = header & 0x0F;
            int offBytes = (header >> 4) & 0x0F;
            long length = 0;
            for (int i = 0; i < lenBytes; i++) {
                length |= (long) (rec[o + i] & 0xFF) << (8 * i);
            }
            o += lenBytes;
            Run r = new Run();
            r.vcn = vcn;
            r.length = length;
            if (offBytes == 0) {
                r.lcn = -1;
            } else {
                long delta = 0;
                for (int i = 0; i < offBytes; i++) {
                    delta |= (long) (rec[o + i] & 0xFF) << (8 * i);
                }
                if ((rec[o + offBytes - 1] & 0x80) != 0) {
                    delta -= 1L << (8 * offBytes);
                }
                lcn += delta;
                r.lcn = lcn;
            }
            o += offBytes;
            vcn += length;
            out.add(r);
        }
        return out;
    }

    private byte[] encodeRuns(List<Run> runs) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        long prevLcn = 0;
        for (Run r : runs) {
            int lenBytes = bytesNeededUnsigned(r.length);
            if (r.lcn < 0) {
                out.write(lenBytes);
                writeLe(out, r.length, lenBytes);
            } else {
                long delta = r.lcn - prevLcn;
                int offBytes = bytesNeededSigned(delta);
                out.write((offBytes << 4) | lenBytes);
                writeLe(out, r.length, lenBytes);
                writeLe(out, delta, offBytes);
                prevLcn = r.lcn;
            }
        }
        out.write(0);
        return out.toByteArray();
    }

    private static int bytesNeededUnsigned(long v) {
        int n = 1;
        while (v > 0xFF) { v >>= 8; n++; }
        return n;
    }

    private static int bytesNeededSigned(long v) {
        for (int n = 1; n <= 8; n++) {
            long min = -(1L << (8 * n - 1));
            long max = (1L << (8 * n - 1)) - 1;
            if (v >= min && v <= max) return n;
        }
        return 8;
    }

    private static void writeLe(ByteArrayOutputStream out, long v, int n) {
        for (int i = 0; i < n; i++) out.write((int) (v >> (8 * i)) & 0xFF);
    }

    private byte[] readViaRuns(List<Run> runs, long offset, int length)
            throws IOException {
        byte[] out = new byte[length];
        long pos = offset;
        int done = 0;
        while (done < length) {
            long clusterIndex = pos / clusterBytes;
            int inCluster = (int) (pos % clusterBytes);
            Run run = null;
            for (Run r : runs) {
                if (clusterIndex >= r.vcn && clusterIndex < r.vcn + r.length) {
                    run = r;
                    break;
                }
            }
            int chunk = Math.min(length - done, clusterBytes - inCluster);
            if (run == null || run.lcn < 0) {
                // Hueco: ceros.
                done += chunk;
                pos += chunk;
                continue;
            }
            long lcn = run.lcn + (clusterIndex - run.vcn);
            long lba = lcn * clusterBytes / sectorSize + inCluster / sectorSize;
            int sectorOff = inCluster % sectorSize;
            int sectors = (sectorOff + chunk + sectorSize - 1) / sectorSize;
            byte[] data = dev.read(lba, sectors);
            System.arraycopy(data, sectorOff, out, done, chunk);
            done += chunk;
            pos += chunk;
        }
        return out;
    }

    private void writeViaRuns(List<Run> runs, long offset, byte[] data)
            throws IOException {
        long pos = offset;
        int done = 0;
        while (done < data.length) {
            long clusterIndex = pos / clusterBytes;
            int inCluster = (int) (pos % clusterBytes);
            Run run = null;
            for (Run r : runs) {
                if (clusterIndex >= r.vcn && clusterIndex < r.vcn + r.length) {
                    run = r;
                    break;
                }
            }
            if (run == null || run.lcn < 0) {
                throw new IOException("Escritura fuera del flujo NTFS");
            }
            long lcn = run.lcn + (clusterIndex - run.vcn);
            long lba = lcn * clusterBytes / sectorSize;
            int chunk = Math.min(data.length - done,
                    clusterBytes - inCluster);
            if (inCluster == 0 && chunk == clusterBytes) {
                dev.write(lba, Arrays.copyOfRange(data, done, done + chunk));
            } else {
                // Leer-modificar-escribir el clúster parcial.
                byte[] cluster = dev.read(lba, clusterBytes / sectorSize);
                System.arraycopy(data, done, cluster, inCluster, chunk);
                dev.write(lba, cluster);
            }
            done += chunk;
            pos += chunk;
        }
    }

    private byte[] readStream(byte[] rec, Attr a, long offset, long length)
            throws IOException {
        if (!a.nonResident) {
            int from = (int) Math.min(offset, a.valueLength);
            int n = (int) Math.min(length, a.valueLength - from);
            return Arrays.copyOfRange(rec, a.valueOffset + from,
                    a.valueOffset + from + Math.max(0, n));
        }
        List<Run> runs = decodeRuns(rec, a);
        long avail = Math.max(0, Math.min(length, a.dataSize - offset));
        return readViaRuns(runs, offset, (int) avail);
    }

    // ── Mapas de bits ──────────────────────────────────────────

    private static boolean bitGet(byte[] map, long bit) {
        int idx = (int) (bit / 8);
        if (idx < 0 || idx >= map.length) return true;
        return (map[idx] & (1 << (bit % 8))) != 0;
    }

    private static void bitSet(byte[] map, long bit, boolean used) {
        int idx = (int) (bit / 8);
        if (idx < 0 || idx >= map.length) return;
        if (used) map[idx] |= (byte) (1 << (bit % 8));
        else map[idx] &= (byte) ~(1 << (bit % 8));
    }

    private void ensureVolumeBitmap() throws IOException {
        if (volumeBitmap != null) return;
        byte[] rec = readRecord(6);
        Attr data = findAttr(rec, ATTR_DATA, "");
        if (data == null) {
            throw new UsbFsException("Falta el mapa de espacio libre NTFS ($Bitmap).");
        }
        volumeBitmap = readStream(rec, data, 0, data.dataSize);
        long needed = (totalBytes() / clusterBytes + 7) / 8;
        if (volumeBitmap.length < needed) {
            volumeBitmap = Arrays.copyOf(volumeBitmap, (int) needed);
        }
    }

    private void flushVolumeBitmap() throws IOException {
        if (!volumeBitmapDirty || volumeBitmap == null) return;
        byte[] rec = readRecord(6);
        Attr data = findAttr(rec, ATTR_DATA, "");
        if (data != null && data.nonResident) {
            writeViaRuns(decodeRuns(rec, data), 0,
                    Arrays.copyOf(volumeBitmap, (int) data.dataSize));
        }
        volumeBitmapDirty = false;
    }

    private void ensureMftBitmap() throws IOException {
        if (mftBitmap != null) return;
        byte[] rec = readRecord(0);
        Attr bm = findAttr(rec, ATTR_BITMAP, "");
        if (bm == null) {
            throw new UsbFsException("Falta el mapa de registros NTFS.");
        }
        mftBitmap = readStream(rec, bm, 0, bm.dataSize);
    }

    private void flushMftBitmap() throws IOException {
        if (!mftBitmapDirty || mftBitmap == null) return;
        byte[] rec = readRecord(0);
        Attr bm = findAttr(rec, ATTR_BITMAP, "");
        if (bm != null) {
            if (bm.nonResident) {
                writeViaRuns(decodeRuns(rec, bm), 0,
                        Arrays.copyOf(mftBitmap, (int) bm.dataSize));
            } else {
                System.arraycopy(mftBitmap, 0, rec, bm.valueOffset,
                        Math.min(mftBitmap.length, bm.valueLength));
                writeRecord(0, rec);
            }
        }
        mftBitmapDirty = false;
    }

    /** Reserva clústeres contiguos si puede; devuelve tramos. */
    private List<Run> allocClusters(long count) throws IOException {
        ensureVolumeBitmap();
        List<Run> runs = new ArrayList<>();
        long clusters = totalBytes() / clusterBytes;
        long remaining = count;
        long vcn = 0;
        long start = allocHintCluster;
        for (long scanned = 0; scanned < clusters && remaining > 0; scanned++) {
            long c = start + scanned;
            if (c >= clusters) c -= clusters;
            if (bitGet(volumeBitmap, c)) continue;
            // Tramo libre desde c.
            long len = 0;
            while (len < remaining && c + len < clusters
                    && !bitGet(volumeBitmap, c + len)) {
                len++;
            }
            for (long i = 0; i < len; i++) bitSet(volumeBitmap, c + i, true);
            volumeBitmapDirty = true;
            Run r = new Run();
            r.vcn = vcn;
            r.lcn = c;
            r.length = len;
            runs.add(r);
            vcn += len;
            remaining -= len;
            allocHintCluster = c + len;
            scanned += len - 1;
        }
        if (remaining > 0) {
            // Deshacer la reserva parcial.
            for (Run r : runs) {
                for (long i = 0; i < r.length; i++) {
                    bitSet(volumeBitmap, r.lcn + i, false);
                }
            }
            throw new UsbFsException(
                    "La USB está llena: no queda espacio libre.");
        }
        return runs;
    }

    private void freeRuns(List<Run> runs) throws IOException {
        ensureVolumeBitmap();
        for (Run r : runs) {
            if (r.lcn < 0) continue;
            for (long i = 0; i < r.length; i++) {
                bitSet(volumeBitmap, r.lcn + i, false);
            }
        }
        volumeBitmapDirty = true;
    }

    // ── Directorios (índice $I30) ──────────────────────────────

    private static final class DirEntry {
        long record;
        int seq;
        String name;
        int namespace;
        boolean dir;
        long size;
        long modifiedMs;
        byte[] key; // valor $FILE_NAME tal cual, para reconstruir
    }

    private static long ntfsToMs(long ft) {
        if (ft == 0) return 0;
        return ft / 10000 - 11644473600000L;
    }

    private static long msToNtfs(long ms) {
        return (ms + 11644473600000L) * 10000;
    }

    private DirEntry parseIndexEntry(byte[] data, int o) {
        DirEntry e = new DirEntry();
        long ref = Le.u64(data, o);
        e.record = ref & 0xFFFFFFFFFFFFL;
        e.seq = (int) (ref >> 48);
        int keyLen = Le.u16(data, o + 10);
        int keyOff = o + 16;
        if (keyOff + keyLen > data.length || keyLen < 66) return null;
        e.key = Arrays.copyOfRange(data, keyOff, keyOff + keyLen);
        e.size = Le.u64(e.key, 48); // tamaño real, no el asignado (40)
        long flags = Le.u32(e.key, 56);
        e.dir = (flags & 0x10000000L) != 0 || (flags & 0x10) != 0;
        e.modifiedMs = ntfsToMs(Le.u64(e.key, 16));
        int nameLen = e.key[64] & 0xFF;
        e.namespace = e.key[65] & 0xFF;
        e.name = Le.utf16(e.key, 66, Math.min(nameLen, (keyLen - 66) / 2));
        return e;
    }

    private void collectIndexEntries(byte[] data, int headerOff,
                                     List<DirEntry> out) {
        // Cabecera de índice: desplazamiento de entradas, tamaño…
        int entriesOff = headerOff + (int) Le.u32(data, headerOff);
        int indexLen = (int) Le.u32(data, headerOff + 4);
        int end = Math.min(data.length, headerOff + indexLen);
        int o = entriesOff;
        while (o + 16 <= end) {
            int len = Le.u16(data, o + 8);
            int flags = Le.u16(data, o + 12);
            if (len < 16) break;
            if ((flags & 0x02) == 0) {
                DirEntry e = parseIndexEntry(data, o);
                if (e != null && !e.name.equals(".")) out.add(e);
            }
            o += len;
            if ((flags & 0x02) != 0) break;
        }
    }

    /** Entradas crudas de una carpeta (sin filtrar metadatos). */
    private List<DirEntry> rawList(long dirRecord) throws IOException {
        byte[] rec = readRecord(dirRecord);
        Attr root = findAttr(rec, ATTR_INDEX_ROOT, "$I30");
        if (root == null) {
            throw new UsbFsException("Esa carpeta NTFS no tiene índice legible.");
        }
        List<DirEntry> out = new ArrayList<>();
        // Valor: cabecera de raíz (16) + cabecera de índice.
        collectIndexEntries(rec, root.valueOffset + 16, out);
        Attr alloc = findAttr(rec, ATTR_INDEX_ALLOC, "$I30");
        if (alloc != null && alloc.nonResident) {
            byte[] stream = readStream(rec, alloc, 0, alloc.dataSize);
            for (int off = 0; off + indexBlockSize <= stream.length;
                    off += indexBlockSize) {
                byte[] block = Arrays.copyOfRange(stream, off,
                        off + indexBlockSize);
                if (!"INDX".equals(Le.ascii(block, 0, 4))) continue;
                try {
                    applyFixup(block, "bloque de índice");
                } catch (IOException ignored) {
                    continue;
                }
                collectIndexEntries(block, 24, out);
            }
        }
        // Un mismo archivo puede tener nombre DOS y Win32: quedarse
        // con el Win32/POSIX.
        java.util.Map<Long, DirEntry> best = new java.util.LinkedHashMap<>();
        for (DirEntry e : out) {
            DirEntry cur = best.get(e.record);
            if (cur == null || (cur.namespace == 2 && e.namespace != 2)) {
                best.put(e.record, e);
            }
        }
        return new ArrayList<>(best.values());
    }

    private static boolean isMetadata(DirEntry e) {
        return e.record < 16 || e.name.startsWith("$");
    }

    private long resolveRecord(String path) throws IOException {
        long current = ROOT_RECORD;
        for (String part : Paths.parts(path)) {
            DirEntry found = null;
            for (DirEntry e : rawList(current)) {
                if (up(e.name).equals(up(part))) { found = e; break; }
            }
            if (found == null) {
                throw new UsbFsException(
                        "No se encuentra «" + part + "» en la USB.");
            }
            current = found.record;
        }
        return current;
    }

    private DirEntry findInDir(long dirRecord, String name)
            throws IOException {
        for (DirEntry e : rawList(dirRecord)) {
            if (up(e.name).equals(up(name))) return e;
        }
        return null;
    }

    @Override public synchronized List<Entry> list(String path)
            throws IOException {
        long dir = resolveRecord(path);
        byte[] rec = readRecord(dir);
        if ((Le.u16(rec, 22) & 0x02) == 0 && Paths.parts(path).length > 0) {
            throw new UsbFsException(
                    "«" + Paths.name(path) + "» no es una carpeta.");
        }
        List<Entry> out = new ArrayList<>();
        for (DirEntry e : rawList(dir)) {
            if (isMetadata(e)) continue;
            out.add(new Entry(e.name, e.dir, e.dir ? 0 : e.size,
                    e.modifiedMs));
        }
        return out;
    }

    @Override public synchronized InputStream openRead(String path)
            throws IOException {
        long record = resolveRecord(path);
        byte[] rec = readRecord(record);
        if ((Le.u16(rec, 22) & 0x02) != 0) {
            throw new UsbFsException(
                    "«" + Paths.name(path) + "» es una carpeta, no un archivo.");
        }
        Attr data = findDataAttr(record, rec);
        if (data == null) {
            // Archivo vacío sin $DATA: se lee como cero bytes.
            return new java.io.ByteArrayInputStream(new byte[0]);
        }
        if ((data.flags & 0x0001) != 0) {
            throw new UsbFsException(
                    "«" + Paths.name(path) + "» está comprimido en NTFS "
                    + "y MauriExplorerAr no puede abrirlo directamente. "
                    + "Descomprímelo en un PC o cópialo sin comprimir.");
        }
        if ((data.flags & 0x4000) != 0) {
            throw new UsbFsException(
                    "«" + Paths.name(path) + "» está cifrado en NTFS "
                    + "y solo se puede abrir con la clave de Windows.");
        }
        final byte[] recCopy = rec;
        final Attr dataCopy = data;
        final long size = data.dataSize;
        return new InputStream() {
            private long pos = 0;
            private byte[] buf = new byte[0];
            private int bufPos = 0;

            @Override public int read() throws IOException {
                byte[] one = new byte[1];
                int n = read(one, 0, 1);
                return n < 0 ? -1 : one[0] & 0xFF;
            }

            @Override public int read(byte[] b, int off, int len)
                    throws IOException {
                if (pos >= size) return -1;
                if (bufPos >= buf.length) {
                    int chunk = (int) Math.min(256 * 1024, size - pos);
                    synchronized (NtfsFs.this) {
                        buf = readStream(recCopy, dataCopy, pos, chunk);
                    }
                    if (buf.length == 0) return -1;
                    bufPos = 0;
                }
                int n = Math.min(len, buf.length - bufPos);
                System.arraycopy(buf, bufPos, b, off, n);
                bufPos += n;
                pos += n;
                return n;
            }
        };
    }

    /** $DATA sin nombre, siguiendo la lista de atributos si la hay. */
    private Attr findDataAttr(long record, byte[] rec) throws IOException {
        Attr data = findAttr(rec, ATTR_DATA, "");
        if (data != null) return data;
        Attr list = findAttr(rec, ATTR_LIST, null);
        if (list == null) return null;
        byte[] entries = readStream(rec, list, 0, list.dataSize);
        int o = 0;
        while (o + 26 <= entries.length) {
            int type = (int) Le.u32(entries, o);
            int len = Le.u16(entries, o + 4);
            if (len < 26) break;
            int nameLen = entries[o + 6] & 0xFF;
            long baseRef = Le.u64(entries, o + 16) & 0xFFFFFFFFFFFFL;
            if (type == ATTR_DATA && nameLen == 0 && baseRef != record) {
                byte[] ext = readRecord(baseRef);
                Attr d = findAttr(ext, ATTR_DATA, "");
                if (d != null) return d;
            }
            o += len;
        }
        return null;
    }

    // ── Reconstrucción de registros y atributos ────────────────

    private List<byte[]> attrBlocks(byte[] rec) {
        List<byte[]> out = new ArrayList<>();
        for (Attr a : attrs(rec)) {
            out.add(Arrays.copyOfRange(rec, a.offset, a.offset + a.length));
        }
        return out;
    }

    private static int blockType(byte[] block) {
        return (int) Le.u32(block, 0);
    }

    private static String blockName(byte[] block) {
        int nameLen = block[9] & 0xFF;
        int nameOff = Le.u16(block, 10);
        if (nameLen == 0 || nameOff + nameLen * 2 > block.length) return "";
        return Le.utf16(block, nameOff, nameLen);
    }

    /** Sustituye (o añade) un atributo manteniendo el orden por tipo. */
    private void putAttr(List<byte[]> blocks, byte[] newBlock) {
        int type = blockType(newBlock);
        String name = blockName(newBlock);
        blocks.removeIf(b -> blockType(b) == type
                && blockName(b).equals(name));
        int pos = blocks.size();
        for (int i = 0; i < blocks.size(); i++) {
            int t = blockType(blocks.get(i));
            if (t > type || (t == type
                    && blockName(blocks.get(i)).compareTo(name) > 0)) {
                pos = i;
                break;
            }
        }
        blocks.add(pos, newBlock);
    }

    private void removeAttr(List<byte[]> blocks, int type, String name) {
        blocks.removeIf(b -> blockType(b) == type
                && blockName(b).equals(name));
    }

    private byte[] buildRecord(byte[] template, List<byte[]> blocks)
            throws IOException {
        byte[] rec = new byte[recordSize];
        int usaOffset = Le.u16(template, 4);
        int usaCount = Le.u16(template, 6);
        int attrsOffset = Le.u16(template, 20);
        System.arraycopy(template, 0, rec, 0,
                Math.min(attrsOffset, recordSize));
        // La USA se regenera al escribir; dejarla a cero aquí.
        Arrays.fill(rec, usaOffset, usaOffset + usaCount * 2, (byte) 0);
        int o = attrsOffset;
        for (byte[] block : blocks) {
            if (o + block.length + 8 > recordSize) {
                throw new UsbFsException(
                        "El registro NTFS no tiene sitio para este cambio "
                        + "(archivo muy fragmentado o carpeta enorme). "
                        + "Copia el contenido fuera y vuelve a copiarlo.");
            }
            System.arraycopy(block, 0, rec, o, block.length);
            o += block.length;
        }
        Le.p32(rec, o, 0xFFFFFFFFL);
        Le.p32(rec, o + 4, 8);
        o += 8;
        Le.p32(rec, 24, o);
        Le.p32(rec, 28, recordSize);
        return rec;
    }

    private byte[] residentAttr(int type, String name, byte[] value,
                                int flags, int id) {
        int nameBytes = name.length() * 2;
        int headerLen = 24;
        int valueOffset = headerLen + nameBytes;
        int total = (int) Le.alignUp(valueOffset + value.length, 8);
        byte[] b = new byte[total];
        Le.p32(b, 0, type);
        Le.p32(b, 4, total);
        b[8] = 0;
        b[9] = (byte) name.length();
        Le.p16(b, 10, headerLen);
        Le.p16(b, 12, flags);
        Le.p16(b, 14, id);
        Le.p32(b, 16, value.length);
        Le.p16(b, 20, valueOffset);
        Le.putUtf16(b, headerLen, name);
        System.arraycopy(value, 0, b, valueOffset, value.length);
        return b;
    }

    private byte[] nonResidentAttr(int type, String name, List<Run> runs,
                                   long allocated, long dataSize,
                                   long initialized, int flags, int id) {
        int nameBytes = name.length() * 2;
        int headerLen = 64;
        int runlistOffset = headerLen + nameBytes;
        byte[] runlist = encodeRuns(runs);
        int total = (int) Le.alignUp(runlistOffset + runlist.length, 8);
        byte[] b = new byte[total];
        Le.p32(b, 0, type);
        Le.p32(b, 4, total);
        b[8] = 1;
        b[9] = (byte) name.length();
        Le.p16(b, 10, headerLen);
        Le.p16(b, 12, flags);
        Le.p16(b, 14, id);
        long highest = -1;
        for (Run r : runs) highest = Math.max(highest, r.vcn + r.length - 1);
        Le.p64(b, 16, runs.isEmpty() ? 0 : runs.get(0).vcn);
        Le.p64(b, 24, highest);
        Le.p16(b, 32, runlistOffset);
        Le.p64(b, 40, allocated);
        Le.p64(b, 48, dataSize);
        Le.p64(b, 56, initialized);
        Le.putUtf16(b, headerLen, name);
        System.arraycopy(runlist, 0, b, runlistOffset, runlist.length);
        return b;
    }

    private int nextAttrId(byte[] rec) {
        int id = Le.u16(rec, 40);
        Le.p16(rec, 40, id + 1);
        return id;
    }

    private void checkModifiable(byte[] rec, String name)
            throws IOException {
        if (hasAttrList(rec)) {
            throw new UsbFsException(
                    "«" + name + "» tiene la estructura NTFS repartida "
                    + "en varios registros (muy fragmentado): se puede "
                    + "copiar al teléfono, pero no modificarlo aquí.");
        }
    }

    // ── Índice de carpeta: reconstrucción completa ─────────────

    private static final class NodeItem {
        DirEntry entry;
        int childBlock = -1;
    }

    private byte[] indexEntryBytes(DirEntry e, long childVcn) {
        int keyLen = e.key.length;
        int len = (int) Le.alignUp(16 + keyLen + (childVcn >= 0 ? 8 : 0), 8);
        byte[] b = new byte[len];
        Le.p64(b, 0, e.record | ((long) e.seq << 48));
        Le.p16(b, 8, len);
        Le.p16(b, 10, keyLen);
        Le.p16(b, 12, childVcn >= 0 ? 0x01 : 0x00);
        System.arraycopy(e.key, 0, b, 16, keyLen);
        if (childVcn >= 0) Le.p64(b, len - 8, childVcn);
        return b;
    }

    private byte[] indexEndBytes(long childVcn) {
        int len = childVcn >= 0 ? 24 : 16;
        byte[] b = new byte[len];
        Le.p16(b, 8, len);
        Le.p16(b, 12, 0x02 | (childVcn >= 0 ? 0x01 : 0x00));
        if (childVcn >= 0) Le.p64(b, 16, childVcn);
        return b;
    }

    private long blockVcn(int blockIndex) {
        long unit = clusterBytes <= indexBlockSize ? clusterBytes : sectorSize;
        return (long) blockIndex * indexBlockSize / unit;
    }

    /**
     * Reconstruye el índice $I30 de una carpeta con las entradas
     * dadas (incluidos los metadatos en la raíz). Raíz sola si
     * cabe; si no, bloques INDX en niveles hasta que el nivel
     * superior quepa en la raíz.
     */
    private void rebuildIndex(long dirRecord, List<DirEntry> entries)
            throws IOException {
        byte[] rec = readRecord(dirRecord);
        checkModifiable(rec, "esta carpeta");
        List<byte[]> blocks = attrBlocks(rec);
        Attr oldAlloc = findAttr(rec, ATTR_INDEX_ALLOC, "$I30");
        List<Run> oldRuns = oldAlloc != null && oldAlloc.nonResident
                ? decodeRuns(rec, oldAlloc) : new ArrayList<>();
        removeAttr(blocks, ATTR_INDEX_ROOT, "$I30");
        removeAttr(blocks, ATTR_INDEX_ALLOC, "$I30");
        removeAttr(blocks, ATTR_BITMAP, "$I30");

        entries.sort(Comparator
                .comparing((DirEntry e) -> up(e.name))
                .thenComparing(e -> e.name));

        int attrsOffset = Le.u16(rec, 20);
        int usedWithout = attrsOffset + 8;
        for (byte[] b : blocks) usedWithout += b.length;
        // Sitio para entradas en la raíz: registro menos lo demás,
        // menos cabeceras de raíz/asignación/mapa y entrada final.
        int rootCapacity = recordSize - usedWithout - 24 - 8 - 32 - 16
                - 128 - 64;
        if (rootCapacity < 256) rootCapacity = 256;

        List<NodeItem> level = new ArrayList<>();
        for (DirEntry e : entries) {
            NodeItem item = new NodeItem();
            item.entry = e;
            level.add(item);
        }
        List<List<NodeItem>> indexBlocks = new ArrayList<>();
        List<NodeItem> top = level;
        int topEndChild = -1;
        while (true) {
            int topBytes = 0;
            for (NodeItem item : top) {
                topBytes += indexEntryBytes(item.entry,
                        item.childBlock >= 0 ? 0 : -1).length;
            }
            if (topBytes <= rootCapacity) break;
            // Agrupar este nivel en bloques; el último elemento de
            // cada grupo (menos el final) sube al nivel superior.
            int blockCapacity = indexBlockSize - 64 - 24;
            List<NodeItem> parent = new ArrayList<>();
            List<NodeItem> group = new ArrayList<>();
            int groupBytes = 0;
            for (int i = 0; i < top.size(); i++) {
                NodeItem item = top.get(i);
                int itemBytes = indexEntryBytes(item.entry,
                        item.childBlock >= 0 ? 0 : -1).length;
                if (group.size() > 1
                        && groupBytes + itemBytes > blockCapacity) {
                    NodeItem promoted = group.remove(group.size() - 1);
                    int blockIndex = indexBlocks.size();
                    indexBlocks.add(group);
                    promoted.childBlock = blockIndex;
                    parent.add(promoted);
                    group = new ArrayList<>();
                    groupBytes = 0;
                }
                group.add(item);
                groupBytes += itemBytes;
            }
            int lastBlockIndex = indexBlocks.size();
            indexBlocks.add(group);
            // La entrada final del nivel superior apunta al
            // último bloque.
            topEndChild = lastBlockIndex;
            top = parent;
            if (indexBlocks.size() > 100000) {
                throw new UsbFsException("La carpeta es demasiado grande.");
            }
        }

        int nextId = Le.u16(rec, 40);
        if (indexBlocks.isEmpty()) {
            // Todo cabe en la raíz.
            ByteArrayOutputStream value = new ByteArrayOutputStream();
            writeIndexRootHeader(value, false);
            int entriesStart = value.size();
            for (NodeItem item : top) {
                byte[] eb = indexEntryBytes(item.entry, -1);
                value.write(eb, 0, eb.length);
            }
            byte[] end = indexEndBytes(-1);
            value.write(end, 0, end.length);
            byte[] v = value.toByteArray();
            finishIndexHeader(v, entriesStart);
            putAttr(blocks, residentAttr(ATTR_INDEX_ROOT, "$I30", v, 0,
                    nextId++));
        } else {
            // Escribir bloques INDX en clústeres nuevos.
            long allocBytes = (long) indexBlocks.size() * indexBlockSize;
            long allocClusters = Le.alignUp(allocBytes, clusterBytes)
                    / clusterBytes;
            List<Run> runs = allocClusters(allocClusters);
            for (int i = 0; i < indexBlocks.size(); i++) {
                byte[] block = new byte[indexBlockSize];
                System.arraycopy("INDX".getBytes(
                        java.nio.charset.StandardCharsets.US_ASCII),
                        0, block, 0, 4);
                int usaOffset = 40;
                int usaCount = indexBlockSize / sectorSize + 1;
                Le.p16(block, 4, usaOffset);
                Le.p16(block, 6, usaCount);
                Le.p64(block, 16, blockVcn(i));
                int headerOff = 24;
                // Las entradas van tras la USA (40 + conteo*2),
                // alineadas a 8: si empezaran en 40, la USA
                // pisaría la primera entrada del bloque.
                int entriesStart = (int) Le.alignUp(
                        usaOffset + usaCount * 2, 8);
                int entriesOff = entriesStart - headerOff;
                int o = entriesStart;
                List<NodeItem> items = indexBlocks.get(i);
                for (NodeItem item : items) {
                    if (item.entry == null) continue;
                    long childVcn = item.childBlock >= 0
                            ? blockVcn(item.childBlock) : -1;
                    byte[] eb = indexEntryBytes(item.entry, childVcn);
                    System.arraycopy(eb, 0, block, o, eb.length);
                    o += eb.length;
                }
                // Entrada final: con hijo si el grupo lo trae.
                long endChild = -1;
                for (NodeItem item : items) {
                    if (item.entry == null && item.childBlock >= 0) {
                        endChild = blockVcn(item.childBlock);
                    }
                }
                byte[] end = indexEndBytes(endChild);
                System.arraycopy(end, 0, block, o, end.length);
                o += end.length;
                Le.p32(block, headerOff, entriesOff);
                Le.p32(block, headerOff + 4, o - headerOff);
                Le.p32(block, headerOff + 8, indexBlockSize - headerOff);
                Le.p32(block, headerOff + 12, 0);
                // Fixup del bloque.
                int seq = 1;
                Le.p16(block, usaOffset, seq);
                for (int s = 0; s < indexBlockSize / sectorSize; s++) {
                    int endPos = (s + 1) * sectorSize - 2;
                    Le.p16(block, usaOffset + (s + 1) * 2,
                            Le.u16(block, endPos));
                    Le.p16(block, endPos, seq);
                }
                writeViaRuns(runs, (long) i * indexBlockSize, block);
            }
            // Raíz con el nivel superior.
            ByteArrayOutputStream value = new ByteArrayOutputStream();
            writeIndexRootHeader(value, true);
            int entriesStart = value.size();
            long endChildVcn = topEndChild >= 0
                    ? blockVcn(topEndChild) : -1;
            for (NodeItem item : top) {
                byte[] eb = indexEntryBytes(item.entry,
                        blockVcn(item.childBlock));
                value.write(eb, 0, eb.length);
            }
            byte[] end = indexEndBytes(endChildVcn);
            value.write(end, 0, end.length);
            byte[] v = value.toByteArray();
            finishIndexHeader(v, entriesStart);
            putAttr(blocks, residentAttr(ATTR_INDEX_ROOT, "$I30", v, 0,
                    nextId++));
            putAttr(blocks, nonResidentAttr(ATTR_INDEX_ALLOC, "$I30", runs,
                    allocClusters * clusterBytes, allocBytes, allocBytes,
                    0, nextId++));
            byte[] bitmapValue = new byte[(indexBlocks.size() + 7) / 8];
            for (int i = 0; i < indexBlocks.size(); i++) {
                bitSet(bitmapValue, i, true);
            }
            putAttr(blocks, residentAttr(ATTR_BITMAP, "$I30", bitmapValue,
                    0, nextId++));
        }
        Le.p16(rec, 40, nextId);
        writeRecord(dirRecord, buildRecord(rec, blocks));
        if (!oldRuns.isEmpty()) freeRuns(oldRuns);
    }

    private void writeIndexRootHeader(ByteArrayOutputStream value,
                                      boolean large) {
        byte[] header = new byte[32];
        Le.p32(header, 0, ATTR_FILE_NAME);
        Le.p32(header, 4, 1); // collation FILE_NAME
        Le.p32(header, 8, indexBlockSize);
        header[12] = (byte) Math.max(1, indexBlockSize / clusterBytes);
        // Cabecera de índice en +16: se completa al final.
        Le.p32(header, 16, 16);
        Le.p32(header, 28, large ? 1 : 0);
        value.write(header, 0, header.length);
    }

    private void finishIndexHeader(byte[] value, int entriesStart) {
        int indexLength = value.length - 16;
        Le.p32(value, 16, 16);
        Le.p32(value, 20, indexLength);
        Le.p32(value, 24, indexLength);
    }

    // ── Crear registros ────────────────────────────────────────

    private long allocRecord() throws IOException {
        ensureMftBitmap();
        long records = (long) mftBitmap.length * 8;
        for (long r = 16; r < records; r++) {
            if (!bitGet(mftBitmap, r)) {
                bitSet(mftBitmap, r, true);
                mftBitmapDirty = true;
                return r;
            }
        }
        extendMft();
        return allocRecord();
    }

    private void extendMft() throws IOException {
        int newRecords = 256;
        long bytes = (long) newRecords * recordSize;
        long clusters = Le.alignUp(bytes, clusterBytes) / clusterBytes;
        List<Run> newRuns = allocClusters(clusters);
        byte[] rec0 = readRecord(0);
        Attr data = findAttr(rec0, ATTR_DATA, "");
        List<Run> runs = decodeRuns(rec0, data);
        long oldClusters = 0;
        for (Run r : runs) oldClusters += r.length;
        for (Run r : newRuns) {
            r.vcn += oldClusters;
            runs.add(r);
        }
        long newSize = data.dataSize + clusters * clusterBytes;
        List<byte[]> blocks = attrBlocks(rec0);
        int id = data.id;
        putAttr(blocks, nonResidentAttr(ATTR_DATA, "", runs,
                newSize, newSize, newSize, data.flags, id));
        // Ampliar el mapa de registros si hace falta.
        Attr bm = findAttr(rec0, ATTR_BITMAP, "");
        long totalRecords = newSize / recordSize;
        long bitmapNeeded = (totalRecords + 7) / 8;
        if (bm != null && bm.dataSize < bitmapNeeded) {
            long bmClusters = Le.alignUp(bitmapNeeded - bm.allocated,
                    clusterBytes) / clusterBytes;
            if (bmClusters > 0) {
                List<Run> bmRuns = bm.nonResident
                        ? decodeRuns(rec0, bm) : new ArrayList<>();
                long bmOldClusters = 0;
                for (Run r : bmRuns) bmOldClusters += r.length;
                List<Run> extra = allocClusters(bmClusters);
                for (Run r : extra) {
                    r.vcn += bmOldClusters;
                    bmRuns.add(r);
                }
                long bmAlloc = (bmOldClusters + bmClusters) * clusterBytes;
                putAttr(blocks, nonResidentAttr(ATTR_BITMAP, "", bmRuns,
                        bmAlloc, bitmapNeeded, bitmapNeeded, bm.flags,
                        bm.id));
            } else if (!bm.nonResident) {
                putAttr(blocks, residentAttr(ATTR_BITMAP, "",
                        new byte[(int) bitmapNeeded], bm.flags, bm.id));
            }
        }
        writeRecord(0, buildRecord(rec0, blocks));
        mftRuns = runs;
        // Registros nuevos a cero.
        byte[] zeros = new byte[(int) Math.min(bytes, 1024 * 1024)];
        long written = 0;
        while (written < clusters * clusterBytes) {
            int chunk = (int) Math.min(zeros.length,
                    clusters * clusterBytes - written);
            writeViaRuns(runs, oldClusters * clusterBytes + written,
                    Arrays.copyOf(zeros, chunk));
            written += chunk;
        }
        if (mftBitmap.length < bitmapNeeded) {
            mftBitmap = Arrays.copyOf(mftBitmap, (int) bitmapNeeded);
        }
        mftBitmapDirty = true;
    }

    private static boolean win32NameOk(String name) {
        if (name.endsWith(".") || name.endsWith(" ")) return false;
        for (char c : name.toCharArray()) {
            if (c < 0x20 || "<>:\"/\\|?*".indexOf(c) >= 0) return false;
        }
        String base = name.split("\\.")[0].toUpperCase();
        return !base.equals("CON") && !base.equals("PRN")
                && !base.equals("AUX") && !base.equals("NUL")
                && !base.matches("COM[1-9]") && !base.matches("LPT[1-9]");
    }

    private byte[] fileNameValue(long parentRecord, int parentSeq,
                                 String name, boolean isDir,
                                 long allocated, long size) {
        byte[] v = new byte[66 + name.length() * 2];
        Le.p64(v, 0, parentRecord | ((long) parentSeq << 48));
        long now = msToNtfs(System.currentTimeMillis());
        Le.p64(v, 8, now);
        Le.p64(v, 16, now);
        Le.p64(v, 24, now);
        Le.p64(v, 32, now);
        Le.p64(v, 40, allocated);
        Le.p64(v, 48, size);
        Le.p32(v, 56, isDir ? 0x10000010L : 0x20L);
        v[64] = (byte) name.length();
        v[65] = (byte) (win32NameOk(name) ? 1 : 0);
        Le.putUtf16(v, 66, name);
        return v;
    }

    private int securityIdOf(long record) {
        try {
            byte[] rec = readRecord(record);
            Attr si = findAttr(rec, ATTR_STANDARD, null);
            if (si != null && !si.nonResident && si.valueLength >= 56) {
                return (int) Le.u32(rec, si.valueOffset + 52);
            }
        } catch (IOException ignored) {}
        return 0;
    }

    /** Crea el registro (sin insertarlo aún en la carpeta padre). */
    private long createRecord(long parentRecord, String name, boolean isDir)
            throws IOException {
        long record = allocRecord();
        byte[] parentRec = readRecord(parentRecord);
        int parentSeq = Le.u16(parentRec, 16);
        byte[] rec = new byte[recordSize];
        System.arraycopy("FILE".getBytes(
                java.nio.charset.StandardCharsets.US_ASCII), 0, rec, 0, 4);
        int usaCount = recordSize / sectorSize + 1;
        int usaOffset = 48;
        int attrsOffset = (int) Le.alignUp(usaOffset + usaCount * 2, 8);
        Le.p16(rec, 4, usaOffset);
        Le.p16(rec, 6, usaCount);
        Le.p16(rec, 16, 1); // secuencia
        Le.p16(rec, 18, 1); // enlaces
        Le.p16(rec, 20, attrsOffset);
        Le.p16(rec, 22, 0x01 | (isDir ? 0x02 : 0x00));
        Le.p32(rec, 28, recordSize);
        Le.p32(rec, 44, record);
        int nextId = 0;
        List<byte[]> blocks = new ArrayList<>();
        byte[] si = new byte[72];
        long now = msToNtfs(System.currentTimeMillis());
        Le.p64(si, 0, now);
        Le.p64(si, 8, now);
        Le.p64(si, 16, now);
        Le.p64(si, 24, now);
        Le.p32(si, 32, isDir ? 0x10000010L : 0x20L);
        Le.p32(si, 52, securityIdOf(parentRecord));
        blocks.add(residentAttr(ATTR_STANDARD, "", si, 0, nextId++));
        blocks.add(residentAttr(ATTR_FILE_NAME, "",
                fileNameValue(parentRecord, parentSeq, name, isDir, 0, 0),
                0, nextId++));
        if (isDir) {
            ByteArrayOutputStream value = new ByteArrayOutputStream();
            writeIndexRootHeader(value, false);
            byte[] end = indexEndBytes(-1);
            value.write(end, 0, end.length);
            byte[] v = value.toByteArray();
            finishIndexHeader(v, 32);
            blocks.add(residentAttr(ATTR_INDEX_ROOT, "$I30", v, 0,
                    nextId++));
        } else {
            blocks.add(residentAttr(ATTR_DATA, "", new byte[0], 0,
                    nextId++));
        }
        Le.p16(rec, 40, nextId);
        writeRecord(record, buildRecord(rec, blocks));
        return record;
    }

    private DirEntry entryFor(long record, String name, boolean isDir,
                              long size, long parentRecord)
            throws IOException {
        byte[] rec = readRecord(record);
        DirEntry e = new DirEntry();
        e.record = record;
        e.seq = Le.u16(rec, 16);
        e.name = name;
        e.dir = isDir;
        e.size = size;
        e.modifiedMs = System.currentTimeMillis();
        byte[] parentRec = readRecord(parentRecord);
        e.key = fileNameValue(parentRecord, Le.u16(parentRec, 16),
                name, isDir,
                isDir ? 0 : Le.alignUp(size, clusterBytes), size);
        return e;
    }

    private void insertIntoParent(long parentRecord, DirEntry entry)
            throws IOException {
        List<DirEntry> entries = rawList(parentRecord);
        entries.removeIf(e -> e.record == entry.record);
        entries.add(entry);
        rebuildIndex(parentRecord, entries);
    }

    private void removeFromParent(long parentRecord, long record)
            throws IOException {
        List<DirEntry> entries = rawList(parentRecord);
        entries.removeIf(e -> e.record == record);
        rebuildIndex(parentRecord, entries);
    }

    // ── Operaciones ────────────────────────────────────────────

    private void markDirty(boolean dirty) {
        try {
            byte[] rec = readRecord(3);
            Attr info = findAttr(rec, ATTR_VOLUME_INFO, null);
            if (info == null || info.nonResident) return;
            int flagsOff = info.valueOffset + 10;
            int flags = Le.u16(rec, flagsOff);
            int next = dirty ? flags | 0x0001 : flags & ~0x0001;
            if (next != flags) {
                Le.p16(rec, flagsOff, next);
                writeRecord(3, rec);
            }
            dirtyFlagSet = dirty;
        } catch (IOException ignored) {}
    }

    private void flushAll() throws IOException {
        flushVolumeBitmap();
        flushMftBitmap();
        dev.sync();
    }

    @Override public synchronized long writeFile(String path, InputStream in,
            long size, Progress progress) throws IOException {
        String parentPath = Paths.parent(path);
        String name = Paths.name(path);
        Paths.checkName(name);
        long parentRecord = resolveRecord(parentPath);
        DirEntry existing = findInDir(parentRecord, name);
        if (existing != null && existing.dir) {
            throw new UsbFsException(
                    "Ya existe una carpeta llamada «" + name + "» en la USB.");
        }
        markDirty(true);
        long record;
        boolean created = false;
        List<Run> oldRuns = new ArrayList<>();
        if (existing != null) {
            record = existing.record;
            byte[] rec = readRecord(record);
            checkModifiable(rec, name);
            Attr data = findAttr(rec, ATTR_DATA, "");
            if (data != null) {
                if ((data.flags & 0x0001) != 0
                        || (data.flags & 0x4000) != 0) {
                    throw new UsbFsException(
                            "«" + name + "» está comprimido o cifrado en "
                            + "NTFS y no se puede sustituir aquí.");
                }
                if (data.nonResident) oldRuns = decodeRuns(rec, data);
            }
        } else {
            record = createRecord(parentRecord, name, false);
            created = true;
        }
        // Reservar y escribir los datos nuevos primero.
        long dataSize = size;
        byte[] spool = null;
        if (dataSize < 0) {
            ByteArrayOutputStream bos = new ByteArrayOutputStream();
            byte[] buf = new byte[256 * 1024];
            int n;
            while ((n = in.read(buf)) >= 0) bos.write(buf, 0, n);
            spool = bos.toByteArray();
            dataSize = spool.length;
            in = new java.io.ByteArrayInputStream(spool);
        }
        long clustersNeeded = dataSize == 0 ? 0
                : Le.alignUp(dataSize, clusterBytes) / clusterBytes;
        List<Run> runs = clustersNeeded == 0
                ? new ArrayList<>() : allocClusters(clustersNeeded);
        long written = 0;
        try {
            byte[] buf = new byte[clusterBytes];
            while (written < dataSize) {
                int filled = 0;
                while (filled < clusterBytes
                        && written + filled < dataSize) {
                    int want = (int) Math.min(clusterBytes - filled,
                            dataSize - written - filled);
                    int n = in.read(buf, filled, want);
                    if (n < 0) break;
                    filled += n;
                }
                if (filled == 0) break;
                if (progress != null && progress.isCancelled()) {
                    throw new UsbFsException("cancelado");
                }
                if (filled < clusterBytes) {
                    Arrays.fill(buf, filled, clusterBytes, (byte) 0);
                }
                writeViaRuns(runs, written, buf);
                written += filled;
                if (progress != null) progress.onProgress(written, dataSize);
            }
            if (written < dataSize) {
                throw new UsbFsException(
                        "El archivo de origen se cortó al copiarlo.");
            }
        } catch (IOException e) {
            try {
                freeRuns(runs);
                if (created) releaseRecord(record);
                flushAll();
            } catch (IOException ignored) {}
            throw e;
        }
        // Actualizar el registro con el nuevo $DATA y tamaños.
        byte[] rec = readRecord(record);
        List<byte[]> blocks = attrBlocks(rec);
        Attr oldData = findAttr(rec, ATTR_DATA, "");
        int dataId = oldData != null ? oldData.id : nextAttrId(rec);
        if (dataSize == 0) {
            putAttr(blocks, residentAttr(ATTR_DATA, "", new byte[0], 0,
                    dataId));
        } else {
            putAttr(blocks, nonResidentAttr(ATTR_DATA, "", runs,
                    clustersNeeded * clusterBytes, dataSize, dataSize,
                    0, dataId));
        }
        updateFileNameAndTimes(blocks, rec, parentRecord, name, false,
                clustersNeeded * clusterBytes, dataSize);
        writeRecord(record, buildRecord(rec, blocks));
        insertIntoParent(parentRecord,
                entryFor(record, name, false, dataSize, parentRecord));
        if (!oldRuns.isEmpty()) freeRuns(oldRuns);
        flushAll();
        return dataSize;
    }

    private void updateFileNameAndTimes(List<byte[]> blocks, byte[] rec,
                                        long parentRecord, String name,
                                        boolean isDir, long allocated,
                                        long size) throws IOException {
        Attr fn = findAttr(rec, ATTR_FILE_NAME, null);
        int fnId = fn != null ? fn.id : nextAttrId(rec);
        byte[] parentRec = readRecord(parentRecord);
        putAttr(blocks, residentAttr(ATTR_FILE_NAME, "",
                fileNameValue(parentRecord, Le.u16(parentRec, 16),
                        name, isDir, allocated, size),
                0, fnId));
        Attr si = findAttr(rec, ATTR_STANDARD, null);
        if (si != null && !si.nonResident) {
            byte[] value = Arrays.copyOfRange(rec, si.valueOffset,
                    si.valueOffset + si.valueLength);
            long now = msToNtfs(System.currentTimeMillis());
            Le.p64(value, 8, now);
            Le.p64(value, 16, now);
            putAttr(blocks, residentAttr(ATTR_STANDARD, "", value, 0,
                    si.id));
        }
    }

    private void releaseRecord(long record) throws IOException {
        ensureMftBitmap();
        bitSet(mftBitmap, record, false);
        mftBitmapDirty = true;
        try {
            byte[] rec = readRecord(record);
            Le.p16(rec, 22, Le.u16(rec, 22) & ~0x01);
            Le.p16(rec, 16, (Le.u16(rec, 16) + 1) & 0xFFFF);
            writeRecord(record, rec);
        } catch (IOException ignored) {}
    }

    @Override public synchronized void mkdir(String path) throws IOException {
        long parentRecord = resolveRecord(Paths.parent(path));
        String name = Paths.name(path);
        Paths.checkName(name);
        if (findInDir(parentRecord, name) != null) {
            throw new UsbFsException(
                    "Ya existe «" + name + "» en esa carpeta de la USB.");
        }
        markDirty(true);
        long record = createRecord(parentRecord, name, true);
        insertIntoParent(parentRecord,
                entryFor(record, name, true, 0, parentRecord));
        flushAll();
    }

    @Override public synchronized void rename(String from, String to)
            throws IOException {
        long srcParent = resolveRecord(Paths.parent(from));
        DirEntry entry = findInDir(srcParent, Paths.name(from));
        if (entry == null) {
            throw new UsbFsException(
                    "No se encuentra «" + Paths.name(from) + "» en la USB.");
        }
        long destParent = resolveRecord(Paths.parent(to));
        String destName = Paths.name(to);
        Paths.checkName(destName);
        if (findInDir(destParent, destName) != null) {
            throw new UsbFsException(
                    "Ya existe «" + destName + "» en esa carpeta de la USB.");
        }
        if (entry.dir) {
            String[] fp = Paths.parts(from);
            String[] tp = Paths.parts(to);
            if (tp.length > fp.length) {
                boolean inside = true;
                for (int i = 0; i < fp.length; i++) {
                    if (!up(fp[i]).equals(up(tp[i]))) inside = false;
                }
                if (inside) {
                    throw new UsbFsException(
                            "No se puede mover una carpeta dentro de sí misma.");
                }
            }
        }
        markDirty(true);
        byte[] rec = readRecord(entry.record);
        checkModifiable(rec, entry.name);
        List<byte[]> blocks = attrBlocks(rec);
        long allocated = entry.dir ? 0
                : Le.alignUp(entry.size, clusterBytes);
        updateFileNameAndTimes(blocks, rec, destParent, destName,
                entry.dir, allocated, entry.size);
        writeRecord(entry.record, buildRecord(rec, blocks));
        if (srcParent == destParent) {
            List<DirEntry> entries = rawList(srcParent);
            entries.removeIf(e -> e.record == entry.record);
            entries.add(entryFor(entry.record, destName, entry.dir,
                    entry.size, destParent));
            rebuildIndex(srcParent, entries);
        } else {
            removeFromParent(srcParent, entry.record);
            insertIntoParent(destParent,
                    entryFor(entry.record, destName, entry.dir,
                            entry.size, destParent));
        }
        flushAll();
    }

    @Override public synchronized void delete(String path) throws IOException {
        long parentRecord = resolveRecord(Paths.parent(path));
        DirEntry entry = findInDir(parentRecord, Paths.name(path));
        if (entry == null) {
            throw new UsbFsException(
                    "No se encuentra «" + Paths.name(path) + "» en la USB.");
        }
        markDirty(true);
        deleteRecursive(entry);
        removeFromParent(parentRecord, entry.record);
        flushAll();
    }

    private void deleteRecursive(DirEntry entry) throws IOException {
        byte[] rec = readRecord(entry.record);
        checkModifiable(rec, entry.name);
        if (entry.dir) {
            for (DirEntry child : rawList(entry.record)) {
                if (isMetadata(child)) continue;
                deleteRecursive(child);
                removeFromParent(entry.record, child.record);
            }
            Attr alloc = findAttr(rec, ATTR_INDEX_ALLOC, "$I30");
            if (alloc != null && alloc.nonResident) {
                freeRuns(decodeRuns(rec, alloc));
            }
        }
        int links = Le.u16(rec, 18);
        if (links > 1) {
            Le.p16(rec, 18, links - 1);
            writeRecord(entry.record, rec);
            return;
        }
        for (Attr a : attrs(rec)) {
            if (a.type == ATTR_DATA && a.nonResident) {
                freeRuns(decodeRuns(rec, a));
            }
        }
        releaseRecord(entry.record);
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
