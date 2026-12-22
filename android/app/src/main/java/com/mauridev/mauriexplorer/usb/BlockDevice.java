package com.mauridev.mauriexplorer.usb;

import java.io.IOException;

/**
 * Dispositivo de bloques (la USB leída directamente por BOT/SCSI
 * en Kotlin, o una imagen en las pruebas locales).
 * Creado por Mauricio Flores.
 */
public interface BlockDevice {
    int sectorSize();
    long sectorCount();
    /** Lee {@code count} sectores desde {@code lba}. */
    byte[] read(long lba, int count) throws IOException;
    /** Escribe {@code data} (múltiplo del tamaño de sector) en {@code lba}. */
    void write(long lba, byte[] data) throws IOException;
    /** Vuelca la caché del dispositivo (SYNCHRONIZE CACHE). */
    void sync() throws IOException;
    void close();
}
