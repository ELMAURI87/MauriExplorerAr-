package com.mauridev.mauriexplorer

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.UsbConstants
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbDeviceConnection
import android.hardware.usb.UsbEndpoint
import android.hardware.usb.UsbInterface
import android.hardware.usb.UsbManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.content.ContextCompat
import com.mauridev.mauriexplorer.usb.BlockDevice
import com.mauridev.mauriexplorer.usb.Partitions
import com.mauridev.mauriexplorer.usb.UsbFs
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * USB directa (v2.0.31): MauriExplorerAr lee la memoria del
 * puerto C ella misma con la USB Host API (BOT/SCSI), sin
 * depender de que Android la monte y sin formatear. Mauricio
 * tiene memorias FAT32, exFAT y NTFS y quiere que las detecte
 * «sea como sea»: los tres formatos se abren con lectura y
 * escritura (motores en com.mauridev.mauriexplorer.usb).
 * Creado por Mauricio Flores.
 */
object UsbDirect {
    private const val ACTION_PERMISSION =
        "com.mauridev.mauriexplorer.USB_PERMISSION"
    private val executor = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    var eventSink: EventChannel.EventSink? = null

    private var device: UsbDevice? = null
    private var bot: BotDevice? = null
    private var partitions: List<Partitions.Partition> = emptyList()
    private var fs: UsbFs? = null
    private var fsPartition: Partitions.Partition? = null
    private var deviceLabel: String = ""
    private var diagnostic: String = ""
    private val cancelled = AtomicBoolean(false)
    private var permissionReceiver: BroadcastReceiver? = null
    private var detachReceiver: BroadcastReceiver? = null

    private fun context(): Context = NativeBridge.appContext

    private fun emit(event: Map<String, Any?>) {
        main.post { eventSink?.success(event) }
    }

    /** Estado para la UI y para el selector Mover/Copiar/Guardar. */
    fun stateMap(): Map<String, Any?> {
        val current = fs
        val part = fsPartition
        return mapOf(
            "open" to (current != null && part != null),
            "deviceName" to deviceLabel,
            "fs" to (part?.fs ?: "unknown"),
            "fsLabel" to (part?.fsLabel() ?: ""),
            "label" to (try { current?.label() ?: "" } catch (e: Exception) { "" }),
            "totalBytes" to (current?.totalBytes() ?: 0L),
            "freeBytes" to (try { current?.freeBytes() ?: 0L }
                catch (e: Exception) { 0L }),
            "writable" to (current?.writable() ?: false),
            "diagnostic" to diagnostic)
    }

    fun handle(method: String, args: Map<String, Any?>?,
               result: MethodChannel.Result) {
        when (method) {
            "usbDirectState" -> result.success(stateMap())
            "usbDirectCancel" -> {
                cancelled.set(true)
                result.success(true)
            }
            else -> executor.execute {
                val out: Map<String, Any?> = try {
                    when (method) {
                        "usbDirectOpen" ->
                            open(args?.get("deviceId") as? String)
                        "usbDirectSelect" ->
                            select((args?.get("index") as? Number)?.toInt() ?: 0)
                        "usbDirectList" -> list(args?.get("path") as? String ?: "/")
                        "usbDirectCopyOut" -> copyOut(
                            args?.get("path") as? String ?: "",
                            args?.get("destPath") as? String ?: "")
                        "usbDirectCopyIn" -> copyIn(
                            args?.get("srcPath") as? String ?: "",
                            args?.get("destDir") as? String ?: "/")
                        "usbDirectMkdir" -> simple {
                            requireFs().mkdir(args?.get("path") as? String ?: "")
                        }
                        "usbDirectRename" -> simple {
                            requireFs().rename(
                                args?.get("from") as? String ?: "",
                                args?.get("to") as? String ?: "")
                        }
                        "usbDirectDelete" -> simple {
                            requireFs().delete(args?.get("path") as? String ?: "")
                        }
                        "usbDirectClose" -> simple { closeInternal() }
                        else -> mapOf("ok" to false,
                            "message" to "Operación USB no conocida.")
                    }
                } catch (e: UsbFs.UsbFsException) {
                    mapOf("ok" to false, "message" to (e.message ?: "Error USB"),
                        "diagnostic" to diagnostic)
                } catch (e: IOException) {
                    mapOf("ok" to false,
                        "message" to friendlyIo(e),
                        "diagnostic" to diagnostic)
                } catch (e: Exception) {
                    mapOf("ok" to false,
                        "message" to ("No se pudo completar la operación "
                            + "en la USB. Si la retiraste, vuelve a conectarla "
                            + "y ábrela de nuevo."),
                        "diagnostic" to diagnostic)
                }
                main.post { result.success(out) }
            }
        }
    }

    private fun simple(block: () -> Unit): Map<String, Any?> {
        block()
        return mapOf("ok" to true, "state" to stateMap())
    }

    private fun friendlyIo(e: IOException): String {
        val m = e.message ?: ""
        return when {
            m.contains("cancelado") -> "cancelado"
            m.contains("desconect", ignoreCase = true) ->
                "La USB se desconectó durante la operación. " +
                    "Vuelve a conectarla y ábrela de nuevo."
            else -> "La USB no respondió ($m). Comprueba que sigue " +
                "conectada al puerto C y vuelve a abrirla."
        }
    }

    private fun requireFs(): UsbFs =
        fs ?: throw UsbFs.UsbFsException(
            "La USB directa no está abierta. Toca su tarjeta en LOCAL " +
                "y elige «Abrir USB directamente».")

    // ── Apertura: permiso, BOT, particiones ────────────────────

    private fun open(deviceId: String?): Map<String, Any?> {
        closeInternal()
        val um = context().getSystemService(Context.USB_SERVICE) as UsbManager
        val candidates = um.deviceList.values.filter { isMassStorage(it) }
        val chosen = candidates.firstOrNull { it.deviceName == deviceId }
            ?: candidates.firstOrNull()
            ?: return mapOf("ok" to false,
                "message" to "No se ve ninguna memoria USB en el puerto C. " +
                    "Conéctala y vuelve a tocar la tarjeta.",
                "diagnostic" to "Sin dispositivos de almacenamiento USB.")
        device = chosen
        deviceLabel = listOfNotNull(
            try { chosen.productName } catch (e: Exception) { null },
            try { chosen.manufacturerName } catch (e: Exception) { null })
            .firstOrNull { it.isNotBlank() } ?: "Memoria USB"
        if (!um.hasPermission(chosen)) {
            requestPermission(um, chosen)
            // La respuesta llega por el receptor; Dart espera el
            // evento usbPermission y reintenta la apertura.
            return mapOf("ok" to false, "needsPermission" to true,
                "message" to "Android pide permiso para que " +
                    "MauriExplorerAr lea la USB directamente. " +
                    "Acepta el aviso del sistema.")
        }
        return openWithPermission(um, chosen)
    }

    private fun requestPermission(um: UsbManager, chosen: UsbDevice) {
        registerDetachReceiver()
        if (permissionReceiver == null) {
            val r = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    if (intent?.action != ACTION_PERMISSION) return
                    val granted = intent.getBooleanExtra(
                        UsbManager.EXTRA_PERMISSION_GRANTED, false)
                    emit(mapOf("type" to "usbPermission",
                        "granted" to granted))
                }
            }
            permissionReceiver = r
            ContextCompat.registerReceiver(context(), r,
                IntentFilter(ACTION_PERMISSION),
                ContextCompat.RECEIVER_NOT_EXPORTED)
        }
        val flags = if (Build.VERSION.SDK_INT >= 31) {
            PendingIntent.FLAG_MUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val pending = PendingIntent.getBroadcast(
            context(), 0, Intent(ACTION_PERMISSION).setPackage(
                context().packageName), flags)
        um.requestPermission(chosen, pending)
    }

    private fun openWithPermission(um: UsbManager,
                                   chosen: UsbDevice): Map<String, Any?> {
        registerDetachReceiver()
        val connection = um.openDevice(chosen)
            ?: return mapOf("ok" to false,
                "message" to "Android no dejó abrir la USB. Desconéctala, " +
                    "vuelve a conectarla y acepta el permiso cuando salga.",
                "diagnostic" to "openDevice devolvió null para $deviceLabel")
        val botDevice = try {
            BotDevice(chosen, connection)
        } catch (e: Exception) {
            try { connection.close() } catch (ignored: Exception) {}
            return mapOf("ok" to false,
                "message" to (e.message
                    ?: "Esta USB no usa el protocolo de almacenamiento habitual."),
                "diagnostic" to diagnosticFor(chosen, e.message))
        }
        bot = botDevice
        diagnostic = botDevice.diagnostic
        partitions = try {
            Partitions.scan(botDevice)
        } catch (e: Exception) {
            closeInternal()
            return mapOf("ok" to false,
                "message" to "Se detectó la USB pero no se pudo leer su " +
                    "tabla de particiones. Puede estar dañada o ser un " +
                    "lector sin tarjeta dentro.",
                "diagnostic" to diagnostic)
        }
        diagnostic += "\nParticiones: " + partitions.joinToString("; ") {
            "#${it.index} ${it.typeLabel} ${it.fsLabel()} " +
                "${it.sizeBytes() / 1024 / 1024} MB"
        }
        val supported = partitions.filter { it.supported() }
        if (supported.isEmpty()) {
            val found = partitions.joinToString(", ") { it.fsLabel() }
            return mapOf("ok" to false,
                "message" to "La USB se detectó, pero su formato es " +
                    "$found y MauriExplorerAr abre directamente FAT32, " +
                    "exFAT y NTFS. No hace falta formatearla para " +
                    "detectarla; si quieres abrirla aquí, copia su " +
                    "contenido en un PC y formatéala allí en exFAT.",
                "diagnostic" to diagnostic,
                "partitions" to partitions.map { partitionMap(it) })
        }
        if (supported.size == 1) {
            return select(supported[0].index)
        }
        return mapOf("ok" to true, "needsPartition" to true,
            "deviceName" to deviceLabel,
            "partitions" to partitions.map { partitionMap(it) },
            "diagnostic" to diagnostic)
    }

    private fun partitionMap(p: Partitions.Partition): Map<String, Any?> =
        mapOf(
            "index" to p.index,
            "startSector" to p.startSector,
            "sectorCount" to p.sectorCount,
            "sectorSize" to p.sectorSize,
            "typeLabel" to p.typeLabel,
            "fs" to p.fs,
            "fsLabel" to p.fsLabel(),
            "sizeBytes" to p.sizeBytes(),
            "supported" to p.supported(),
            "writable" to p.writable())

    private fun select(index: Int): Map<String, Any?> {
        val botDevice = bot ?: return mapOf("ok" to false,
            "message" to "La USB ya no está conectada. Vuelve a abrirla.")
        val part = partitions.firstOrNull { it.index == index }
            ?: return mapOf("ok" to false,
                "message" to "Esa partición ya no existe en la USB.")
        try { fs?.close() } catch (e: Exception) {}
        fs = null
        fsPartition = null
        val opened = Partitions.openFs(botDevice, part)
        fs = opened
        fsPartition = part
        // Listado raíz de comprobación: si el formato está dañado,
        // que falle aquí con mensaje claro y no al navegar.
        opened.list("/")
        emit(mapOf("type" to "usbState", "state" to stateMap()))
        return mapOf("ok" to true, "state" to stateMap(),
            "partitions" to partitions.map { partitionMap(it) },
            "diagnostic" to diagnostic)
    }

    private fun isMassStorage(device: UsbDevice): Boolean {
        if (device.deviceClass == UsbConstants.USB_CLASS_MASS_STORAGE) {
            return true
        }
        for (i in 0 until device.interfaceCount) {
            if (device.getInterface(i).interfaceClass ==
                UsbConstants.USB_CLASS_MASS_STORAGE) return true
        }
        return false
    }

    private fun diagnosticFor(device: UsbDevice, error: String?): String =
        "Dispositivo: $deviceLabel (VID ${device.vendorId}, " +
            "PID ${device.productId})\nError: ${error ?: "sin detalle"}"

    private fun registerDetachReceiver() {
        if (detachReceiver != null) return
        val r = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                if (intent?.action !=
                    UsbManager.ACTION_USB_DEVICE_DETACHED) return
                @Suppress("DEPRECATION")
                val detached = intent.getParcelableExtra<UsbDevice>(
                    UsbManager.EXTRA_DEVICE)
                if (detached != null && device != null &&
                    detached.deviceName != device?.deviceName) return
                executor.execute {
                    val wasOpen = fs != null || bot != null
                    closeInternal()
                    if (wasOpen) {
                        emit(mapOf("type" to "usbDetached",
                            "state" to stateMap()))
                    }
                }
            }
        }
        detachReceiver = r
        ContextCompat.registerReceiver(context(), r,
            IntentFilter(UsbManager.ACTION_USB_DEVICE_DETACHED),
            ContextCompat.RECEIVER_EXPORTED)
    }

    private fun closeInternal() {
        try { fs?.close() } catch (e: Exception) {}
        fs = null
        fsPartition = null
        try { bot?.close() } catch (e: Exception) {}
        bot = null
        device = null
        partitions = emptyList()
    }

    // ── Operaciones ────────────────────────────────────────────

    private fun list(path: String): Map<String, Any?> {
        val entries = requireFs().list(path)
        return mapOf("ok" to true, "state" to stateMap(),
            "entries" to entries.map {
                mapOf("name" to it.name, "dir" to it.dir,
                    "size" to it.size, "modifiedMs" to it.modifiedMs)
            })
    }

    private val progress = object : UsbFs.Progress {
        override fun onProgress(done: Long, total: Long) {
            emit(mapOf("type" to "usbProgress",
                "done" to done, "total" to total))
        }
        override fun isCancelled(): Boolean = cancelled.get()
    }

    private fun copyOut(path: String, destPath: String): Map<String, Any?> {
        cancelled.set(false)
        val dest = File(destPath)
        dest.parentFile?.mkdirs()
        var unique = dest
        var n = 1
        while (unique.exists()) {
            val dot = dest.name.lastIndexOf('.')
            unique = if (dot > 0) {
                File(dest.parentFile,
                    "${dest.name.substring(0, dot)} ($n)${dest.name.substring(dot)}")
            } else {
                File(dest.parentFile, "${dest.name} ($n)")
            }
            n++
        }
        try {
            requireFs().openRead(path).use { input ->
                FileOutputStream(unique).use { output ->
                    UsbFs.copyStream(input, output, -1, progress)
                }
            }
        } catch (e: Exception) {
            // Sin archivo parcial: si se retira la USB a mitad o se
            // cancela, lo copiado a medias se limpia.
            try { unique.delete() } catch (ignored: Exception) {}
            throw e
        }
        return mapOf("ok" to true, "path" to unique.absolutePath,
            "size" to unique.length(), "state" to stateMap())
    }

    private fun copyIn(srcPath: String, destDir: String): Map<String, Any?> {
        cancelled.set(false)
        val src = File(srcPath)
        if (!src.isFile) {
            return mapOf("ok" to false,
                "message" to "Ese archivo ya no está en el teléfono.")
        }
        val destPath = if (destDir == "/") "/${src.name}"
            else "$destDir/${src.name}"
        FileInputStream(src).use { input ->
            requireFs().writeFile(destPath, input, src.length(), progress)
        }
        return mapOf("ok" to true, "path" to destPath,
            "size" to src.length(), "state" to stateMap())
    }

    /**
     * Transporte BOT (Bulk-Only Transport) + comandos SCSI:
     * INQUIRY, TEST UNIT READY, READ CAPACITY, READ(10),
     * WRITE(10), SYNCHRONIZE CACHE y REQUEST SENSE.
     */
    private class BotDevice(
        private val device: UsbDevice,
        private val connection: UsbDeviceConnection
    ) : BlockDevice {
        private val iface: UsbInterface
        private val epIn: UsbEndpoint
        private val epOut: UsbEndpoint
        private val tag = AtomicInteger(1)
        private var sectorSizeValue = 512
        private var sectorCountValue = 0L
        var diagnostic: String = ""
            private set

        init {
            var foundIface: UsbInterface? = null
            var foundIn: UsbEndpoint? = null
            var foundOut: UsbEndpoint? = null
            for (i in 0 until device.interfaceCount) {
                val candidate = device.getInterface(i)
                if (candidate.interfaceClass !=
                    UsbConstants.USB_CLASS_MASS_STORAGE) continue
                var epInC: UsbEndpoint? = null
                var epOutC: UsbEndpoint? = null
                for (j in 0 until candidate.endpointCount) {
                    val ep = candidate.getEndpoint(j)
                    if (ep.type != UsbConstants.USB_ENDPOINT_XFER_BULK) continue
                    if (ep.direction == UsbConstants.USB_DIR_IN) epInC = ep
                    else epOutC = ep
                }
                if (epInC != null && epOutC != null) {
                    foundIface = candidate
                    foundIn = epInC
                    foundOut = epOutC
                    // Subclase SCSI transparente + protocolo BOT es
                    // lo habitual; si aparece, se prefiere.
                    if (candidate.interfaceSubclass == 6 &&
                        candidate.interfaceProtocol == 80) break
                }
            }
            iface = foundIface ?: throw IOException(
                "Esta USB no ofrece almacenamiento masivo por el puerto " +
                    "(puede ser un lector sin tarjeta o un dispositivo " +
                    "que necesita su propia aplicación).")
            epIn = foundIn!!
            epOut = foundOut!!
            if (!connection.claimInterface(iface, true)) {
                throw IOException(
                    "Android no dejó reclamar la USB: puede estar en uso " +
                        "por otra aplicación. Ciérrala y vuelve a intentarlo.")
            }
            initScsi()
        }

        private fun initScsi() {
            // TEST UNIT READY con reintentos: al conectar, la
            // unidad puede tardar en estar lista.
            var ready = false
            for (attempt in 0 until 20) {
                try {
                    command(byteArrayOf(0x00, 0, 0, 0, 0, 0), null, 0, false)
                    ready = true
                    break
                } catch (e: IOException) {
                    Thread.sleep(250)
                }
            }
            if (!ready) {
                throw IOException(
                    "La USB no se puso lista para leer. Desconéctala, " +
                        "vuelve a conectarla y prueba otra vez.")
            }
            var vendor = ""
            var product = ""
            try {
                val inquiry = ByteArray(36)
                command(byteArrayOf(0x12, 0, 0, 0, 36, 0),
                    inquiry, inquiry.size, true)
                vendor = String(inquiry, 8, 8).trim()
                product = String(inquiry, 16, 16).trim()
            } catch (e: Exception) {}
            val capacity = ByteArray(8)
            command(byteArrayOf(0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0),
                capacity, capacity.size, true)
            val lastLba = ByteBuffer.wrap(capacity)
                .order(ByteOrder.BIG_ENDIAN).getInt(0).toLong() and 0xFFFFFFFFL
            sectorSizeValue = ByteBuffer.wrap(capacity)
                .order(ByteOrder.BIG_ENDIAN).getInt(4)
            if (lastLba == 0xFFFFFFFFL) {
                val cap16 = ByteArray(32)
                command(byteArrayOf(0x9E.toByte(), 0x10, 0, 0, 0, 0, 0, 0, 0, 0,
                    0, 32, 0, 0, 0, 0), cap16, cap16.size, true)
                val buf = ByteBuffer.wrap(cap16).order(ByteOrder.BIG_ENDIAN)
                sectorCountValue = buf.getLong(0) + 1
                sectorSizeValue = buf.getInt(8)
            } else {
                sectorCountValue = lastLba + 1
            }
            if (sectorSizeValue <= 0 || sectorCountValue <= 0) {
                throw IOException(
                    "La USB no informó de su capacidad; puede estar dañada.")
            }
            diagnostic = "USB directa: $vendor $product · " +
                "${sectorCountValue * sectorSizeValue / 1024 / 1024} MB · " +
                "sectores de $sectorSizeValue bytes"
        }

        override fun sectorSize(): Int = sectorSizeValue
        override fun sectorCount(): Long = sectorCountValue

        @Synchronized
        override fun read(lba: Long, count: Int): ByteArray {
            val out = ByteArray(count * sectorSizeValue)
            var doneSectors = 0
            while (doneSectors < count) {
                val chunk = minOf(count - doneSectors, 256)
                val data = ByteArray(chunk * sectorSizeValue)
                val cdb = ByteBuffer.allocate(10).order(ByteOrder.BIG_ENDIAN)
                cdb.put(0x28)
                cdb.put(0)
                cdb.putInt((lba + doneSectors).toInt())
                cdb.put(0)
                cdb.putShort(chunk.toShort())
                cdb.put(0)
                command(cdb.array(), data, data.size, true)
                System.arraycopy(data, 0, out,
                    doneSectors * sectorSizeValue, data.size)
                doneSectors += chunk
            }
            return out
        }

        @Synchronized
        override fun write(lba: Long, data: ByteArray) {
            var doneSectors = 0
            val totalSectors = data.size / sectorSizeValue
            while (doneSectors < totalSectors) {
                val chunk = minOf(totalSectors - doneSectors, 256)
                val slice = data.copyOfRange(
                    doneSectors * sectorSizeValue,
                    (doneSectors + chunk) * sectorSizeValue)
                val cdb = ByteBuffer.allocate(10).order(ByteOrder.BIG_ENDIAN)
                cdb.put(0x2A)
                cdb.put(0)
                cdb.putInt((lba + doneSectors).toInt())
                cdb.put(0)
                cdb.putShort(chunk.toShort())
                cdb.put(0)
                command(cdb.array(), slice, slice.size, false)
                doneSectors += chunk
            }
        }

        @Synchronized
        override fun sync() {
            try {
                command(byteArrayOf(0x35, 0, 0, 0, 0, 0, 0, 0, 0, 0),
                    null, 0, false)
            } catch (e: Exception) {}
        }

        override fun close() {
            try { connection.releaseInterface(iface) } catch (e: Exception) {}
            try { connection.close() } catch (e: Exception) {}
        }

        /**
         * Un comando BOT completo: CBW, fase de datos y CSW.
         * Si la unidad responde error, se pide REQUEST SENSE y
         * se traduce a un mensaje legible.
         */
        private fun command(cdb: ByteArray, data: ByteArray?,
                            dataLength: Int, dataIn: Boolean) {
            val myTag = tag.getAndIncrement()
            val cbw = ByteBuffer.allocate(31).order(ByteOrder.LITTLE_ENDIAN)
            cbw.putInt(0x43425355) // USBC
            cbw.putInt(myTag)
            cbw.putInt(dataLength)
            cbw.put(if (dataIn) 0x80.toByte() else 0)
            cbw.put(0) // LUN 0
            cbw.put(cdb.size.toByte())
            cbw.put(cdb)
            bulkOut(cbw.array(), 31)
            if (data != null && dataLength > 0) {
                if (dataIn) bulkIn(data, dataLength)
                else bulkOut(data, dataLength)
            }
            val csw = ByteArray(13)
            bulkIn(csw, 13)
            val buf = ByteBuffer.wrap(csw).order(ByteOrder.LITTLE_ENDIAN)
            val signature = buf.getInt(0)
            val status = csw[12].toInt() and 0xFF
            if (signature != 0x53425355) {
                resetRecovery()
                throw IOException("Respuesta USB no válida (desconectada?)")
            }
            if (status == 1) {
                val sense = requestSense()
                throw IOException(senseMessage(sense))
            } else if (status != 0) {
                resetRecovery()
                throw IOException(
                    "La USB rechazó la operación (error de fase BOT).")
            }
        }

        private fun bulkOut(data: ByteArray, length: Int) {
            var offset = 0
            while (offset < length) {
                val chunk = minOf(length - offset, 64 * 1024)
                val slice = if (offset == 0 && chunk == length) data
                    else data.copyOfRange(offset, offset + chunk)
                var sent = connection.bulkTransfer(
                    epOut, slice, chunk, 10000)
                if (sent < 0) {
                    connection.controlTransfer(0x02, 0x01, 0,
                        epOut.address, null, 0, 1000)
                    sent = connection.bulkTransfer(
                        epOut, slice, chunk, 10000)
                }
                if (sent < 0) {
                    throw IOException("La USB se desconectó al escribir.")
                }
                offset += sent
            }
        }

        private fun bulkIn(data: ByteArray, length: Int) {
            var offset = 0
            while (offset < length) {
                val chunk = minOf(length - offset, 64 * 1024)
                val slice = ByteArray(chunk)
                var got = connection.bulkTransfer(epIn, slice, chunk, 10000)
                if (got < 0) {
                    connection.controlTransfer(0x02, 0x01, 0,
                        epIn.address, null, 0, 1000)
                    got = connection.bulkTransfer(epIn, slice, chunk, 10000)
                }
                if (got < 0) {
                    throw IOException("La USB se desconectó al leer.")
                }
                System.arraycopy(slice, 0, data, offset, got)
                offset += got
            }
        }

        private fun requestSense(): ByteArray {
            return try {
                val sense = ByteArray(18)
                val myTag = tag.getAndIncrement()
                val cbw = ByteBuffer.allocate(31)
                    .order(ByteOrder.LITTLE_ENDIAN)
                cbw.putInt(0x43425355)
                cbw.putInt(myTag)
                cbw.putInt(sense.size)
                cbw.put(0x80.toByte())
                cbw.put(0)
                cbw.put(6)
                cbw.put(byteArrayOf(0x03, 0, 0, 0, 18, 0))
                bulkOut(cbw.array(), 31)
                bulkIn(sense, sense.size)
                val csw = ByteArray(13)
                bulkIn(csw, 13)
                sense
            } catch (e: Exception) {
                ByteArray(18)
            }
        }

        private fun senseMessage(sense: ByteArray): String {
            val key = if (sense.size > 2) sense[2].toInt() and 0x0F else 0
            val asc = if (sense.size > 12) sense[12].toInt() and 0xFF else 0
            return when {
                asc == 0x3A -> "No hay tarjeta o memoria en el lector USB."
                asc == 0x27 -> "La USB está protegida contra escritura."
                key == 0x02 -> "La USB no está lista (desconectada?)."
                key == 0x03 -> "Error de lectura/escritura en la USB: " +
                    "puede estar dañada."
                key == 0x05 -> "La USB no acepta esa operación."
                key == 0x07 -> "La USB está protegida contra escritura."
                else -> "La USB devolvió un error (clave $key, código $asc)."
            }
        }

        private fun resetRecovery() {
            try {
                connection.controlTransfer(0x21, 0xFF, 0,
                    iface.id, null, 0, 1000)
                connection.controlTransfer(0x02, 0x01, 0,
                    epIn.address, null, 0, 1000)
                connection.controlTransfer(0x02, 0x01, 0,
                    epOut.address, null, 0, 1000)
            } catch (e: Exception) {}
        }
    }
}
