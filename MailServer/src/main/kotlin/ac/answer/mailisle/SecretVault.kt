package ac.answer.mailisle

import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.stereotype.Component
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardOpenOption
import java.nio.file.attribute.PosixFilePermissions
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

internal val secureRandom = SecureRandom()
internal fun randomToken(): String = Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32).also(secureRandom::nextBytes))
internal fun sha256(value: String): String = sha256(value.toByteArray())
internal fun sha256(value: ByteArray): String = java.util.HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(value))

internal fun privateFile(path: Path, initial: () -> ByteArray): ByteArray {
    Files.createDirectories(path.toAbsolutePath().parent)
    if (!Files.exists(path)) {
        try {
            val attrs = if (path.fileSystem.supportedFileAttributeViews().contains("posix"))
                arrayOf(PosixFilePermissions.asFileAttribute(PosixFilePermissions.fromString("rw-------"))) else emptyArray()
            Files.newByteChannel(path, setOf(StandardOpenOption.CREATE_NEW, StandardOpenOption.WRITE), *attrs).use {
                val buffer = java.nio.ByteBuffer.wrap(initial())
                while (buffer.hasRemaining()) it.write(buffer)
            }
        } catch (_: java.nio.file.FileAlreadyExistsException) { /* Another starter won the race. */ }
    }
    return Files.readAllBytes(path)
}

@Component
class SecretVault(properties: MailProperties, jdbc: JdbcTemplate) {
    private val key: SecretKeySpec
    init {
        val path = Path.of(properties.dataDirectory, "credentials.key")
        if (!Files.exists(path) && jdbc.queryForObject("SELECT COUNT(*) FROM mail_account", Long::class.java)!! > 0)
            error("邮箱密钥文件缺失。请恢复与数据库配套的 credentials.key，禁止生成替代密钥。")
        val bytes = privateFile(path) { ByteArray(32).also(secureRandom::nextBytes) }
        require(bytes.size == 32) { "credentials.key 必须为 32 字节" }
        key = SecretKeySpec(bytes, "AES")
    }
    fun encrypt(plaintext: String): String {
        val nonce = ByteArray(12).also(secureRandom::nextBytes)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, nonce))
        return Base64.getEncoder().encodeToString(nonce + cipher.doFinal(plaintext.toByteArray(Charsets.UTF_8)))
    }
    fun decrypt(encoded: String): String {
        val bytes = Base64.getDecoder().decode(encoded)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes.copyOfRange(0, 12)))
        return String(cipher.doFinal(bytes.copyOfRange(12, bytes.size)), Charsets.UTF_8)
    }
}
