package com.mauridev.mauriexplorer.usb;

import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.List;

/**
 * Sistema de archivos de una partición USB abierta directamente
 * (v2.0.31). Los tres formatos de Mauricio —FAT32, exFAT y
 * NTFS— se abren igual: ver, abrir, copiar al teléfono y
 * copiar/mover hacia la USB, crear carpeta, renombrar y borrar,
 * sin que Android monte la unidad y sin formatear.
 * Creado por Mauricio Flores.
 */
public interface UsbFs {
    /** Formato: fat, exfat o ntfs. */
    String kind();
    /** Etiqueta del volumen (puede ser vacía). */
    String label() throws IOException;
    long totalBytes();
    long freeBytes() throws IOException;
    boolean writable();

    /** Entradas de una carpeta («/» es la raíz). */
    List<Entry> list(String path) throws IOException;

    /** Abre un archivo para leerlo por trozos. */
    InputStream openRead(String path) throws IOException;

    /**
     * Crea o sustituye un archivo con el contenido de {@code in}
     * (tamaño conocido para reservar espacio; -1 si no se sabe).
     * Devuelve los bytes escritos.
     */
    long writeFile(String path, InputStream in, long size,
                   Progress progress) throws IOException;

    void mkdir(String path) throws IOException;
    /** Renombra o mueve dentro de la misma USB. */
    void rename(String from, String to) throws IOException;
    /** Borra un archivo o una carpeta con todo su contenido. */
    void delete(String path) throws IOException;
    /** Vuelca cambios y deja el volumen limpio. */
    void sync() throws IOException;
    void close();

    interface Progress {
        void onProgress(long done, long total);
        boolean isCancelled();
    }

    final class Entry {
        public final String name;
        public final boolean dir;
        public final long size;
        public final long modifiedMs;

        public Entry(String name, boolean dir, long size, long modifiedMs) {
            this.name = name;
            this.dir = dir;
            this.size = size;
            this.modifiedMs = modifiedMs;
        }
    }

    /** Error legible en español para enseñar tal cual. */
    class UsbFsException extends IOException {
        public UsbFsException(String message) { super(message); }
    }

    /** Utilidades de rutas dentro de la USB. */
    final class Paths {
        private Paths() {}

        public static String[] parts(String path) {
            String p = path == null ? "/" : path.replace('\\', '/');
            java.util.List<String> out = new java.util.ArrayList<>();
            for (String s : p.split("/")) {
                if (!s.isEmpty() && !s.equals(".")) out.add(s);
            }
            return out.toArray(new String[0]);
        }

        public static String parent(String path) {
            String[] p = parts(path);
            if (p.length <= 1) return "/";
            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < p.length - 1; i++) sb.append('/').append(p[i]);
            return sb.toString();
        }

        public static String name(String path) {
            String[] p = parts(path);
            return p.length == 0 ? "" : p[p.length - 1];
        }

        public static String join(String dir, String name) {
            return dir.equals("/") ? "/" + name : dir + "/" + name;
        }

        public static void checkName(String name) throws UsbFsException {
            if (name == null || name.trim().isEmpty()
                    || name.contains("/") || name.contains("\\")
                    || name.equals(".") || name.equals("..")) {
                throw new UsbFsException(
                        "Nombre no válido: usa un solo nombre, sin / ni \\.");
            }
        }
    }

    /** Copia por trozos con progreso y cancelación. */
    static long copyStream(InputStream in, OutputStream out, long total,
                           Progress progress) throws IOException {
        byte[] buf = new byte[256 * 1024];
        long done = 0;
        int n;
        while ((n = in.read(buf)) >= 0) {
            if (n == 0) continue;
            if (progress != null && progress.isCancelled()) {
                throw new UsbFsException("cancelado");
            }
            out.write(buf, 0, n);
            done += n;
            if (progress != null) progress.onProgress(done, total);
        }
        out.flush();
        return done;
    }
}
