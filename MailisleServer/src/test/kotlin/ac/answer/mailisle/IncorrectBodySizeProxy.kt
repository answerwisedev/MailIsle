package ac.answer.mailisle

import java.net.ServerSocket
import java.net.Socket
import java.nio.charset.StandardCharsets
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread

/** Local test-only IMAP peer that reproduces a provider's incorrect zero text-part size. */
class IncorrectBodySizeProxy(private val upstreamPort: Int, private val rejectUidFlags: Boolean = false,
    private val rejectBoundedSearch: Boolean = false, private val hideUidPlus: Boolean = false,
    /** When set, advertises CONDSTORE and answers STATUS HIGHESTMODSEQ with this value. */
    private val modSeq: java.util.concurrent.atomic.AtomicLong? = null,
    private val qresync: Boolean = false,
    private val dropLoginCount: Int = 0, private val dropCloseCount: Int = 0,
    private val dropBodyCount: Int = 0) : AutoCloseable {
    private val listener=ServerSocket(0,10,java.net.InetAddress.getByName("127.0.0.1"))
    private val sockets=ConcurrentLinkedQueue<Socket>()
    val port: Int get()=listener.localPort
    val replacements=AtomicInteger()
    val fetchCommands=AtomicInteger()
    val partialBodyFetches=AtomicInteger()
    val listCommands=AtomicInteger()
    val combinedHeaderAndStructureFetches=AtomicInteger()
    val boundedSearches=AtomicInteger()
    val connections=AtomicInteger()
    val statusCommands=AtomicInteger()
    val deltaCommands=AtomicInteger()
    var vanished: Long? = null
    val droppedLogins=AtomicInteger()
    val droppedCloses=AtomicInteger()
    val droppedBodies=AtomicInteger()
    private val loginCommand=Regex("""^[a-z0-9]+ (?:LOGIN|AUTHENTICATE) """,RegexOption.IGNORE_CASE)
    private val statusCommand=Regex("""^[a-z0-9]+ STATUS """,RegexOption.IGNORE_CASE)
    private val fetchCommand=Regex("""^[a-z0-9]+ (?:UID )?FETCH """,RegexOption.IGNORE_CASE)
    private val partialBody=Regex("""BODY(?:\.PEEK)?\[[^\]]*\]<\d+\.\d+>""",RegexOption.IGNORE_CASE)
    private val listCommand=Regex("""^[a-z0-9]+ LIST """,RegexOption.IGNORE_CASE)
    private val boundedSearch=Regex("""^[a-z0-9]+ SEARCH .* 1:\d+$""",RegexOption.IGNORE_CASE)
    private val pattern=Regex("""(BODYSTRUCTURE\s+\("TEXT"\s+"PLAIN"\s+\([^)]*\)\s+NIL\s+NIL\s+"QUOTED-PRINTABLE"\s+)\d+""",RegexOption.IGNORE_CASE)
    init {
        thread(isDaemon=true,name="incorrect-body-size-imap") {
            while (!listener.isClosed) {
                val client=runCatching {listener.accept()}.getOrNull() ?: break
                thread(isDaemon=true) {forward(client)}
            }
        }
    }
    private fun forward(client: Socket) {
        val server=runCatching {Socket("127.0.0.1",upstreamPort)}.getOrElse {client.close();return}
        sockets.add(client);sockets.add(server)
        connections.incrementAndGet()
        thread(isDaemon=true) {
            runCatching {
                val input=client.getInputStream().bufferedReader(StandardCharsets.ISO_8859_1)
                val output=server.getOutputStream()
                while (true) {
                    val line=input.readLine() ?: break
                    if (dropBodyCount > droppedBodies.get() && partialBody.containsMatchIn(line)) {
                        droppedBodies.incrementAndGet()
                        client.getOutputStream().apply {
                            write("* BYE Interrupted body read\r\n".toByteArray(StandardCharsets.ISO_8859_1));flush()
                        }
                        client.close(); server.close()
                        break
                    }
                    if (dropCloseCount > droppedCloses.get() &&
                        Regex("^[a-z0-9]+ (?:UNSELECT|CLOSE)$",RegexOption.IGNORE_CASE).matches(line)) {
                        droppedCloses.incrementAndGet()
                        client.getOutputStream().apply {
                            write("* BYE Cleanup connection closed\r\n".toByteArray(StandardCharsets.ISO_8859_1));flush()
                        }
                        client.close();server.close()
                        break
                    }
                    if (dropLoginCount > droppedLogins.get() && loginCommand.containsMatchIn(line)) {
                        droppedLogins.incrementAndGet()
                        client.getOutputStream().apply {
                            write("* BYE Transient login disconnect\r\n".toByteArray(StandardCharsets.ISO_8859_1))
                            flush()
                        }
                        client.close();server.close()
                        break
                    }
                    if (listCommand.containsMatchIn(line)) listCommands.incrementAndGet()
                    if (fetchCommand.containsMatchIn(line)) {
                        fetchCommands.incrementAndGet()
                        if (partialBody.containsMatchIn(line)) partialBodyFetches.incrementAndGet()
                        if (line.contains("HEADER.FIELDS",true) && line.contains("BODYSTRUCTURE",true))
                            combinedHeaderAndStructureFetches.incrementAndGet()
                    }
                    if (statusCommand.containsMatchIn(line)) statusCommands.incrementAndGet()
                    val bounded = boundedSearch.containsMatchIn(line)
                    if (bounded) boundedSearches.incrementAndGet()
                    if (modSeq != null && line.contains(" ENABLE ",true)) {
                        val capability = line.substringAfterLast(' ')
                        client.getOutputStream().apply {
                            write("* ENABLED $capability\r\n${line.substringBefore(' ')} OK enabled\r\n".toByteArray())
                            flush()
                        }
                        continue
                    }
                    val command = if (modSeq != null && line.contains(" EXAMINE ",true) && line.contains(" (")) {
                        if (line.contains("QRESYNC")) deltaCommands.incrementAndGet()
                        line.substringBefore(" (")
                    } else if (modSeq != null && line.contains("CHANGEDSINCE",true)) {
                        deltaCommands.incrementAndGet()
                        line.substringBefore(" (CHANGEDSINCE")
                    } else if (rejectBoundedSearch && bounded ||
                        rejectUidFlags && line.contains(" UID FETCH ", true) && line.endsWith("(UID FLAGS)", true)) {
                        line.substringBefore(' ') + " UNSUPPORTED"
                    } else if (modSeq != null && statusCommand.containsMatchIn(line)) {
                        line.replace(Regex(" HIGHESTMODSEQ",RegexOption.IGNORE_CASE),"")
                    } else line
                    output.write((command+"\r\n").toByteArray(StandardCharsets.ISO_8859_1));output.flush()
                }
            }
        }
        try {
            val input=server.getInputStream().bufferedReader(StandardCharsets.ISO_8859_1)
            val output=client.getOutputStream()
            while (true) {
                val line=input.readLine() ?: break
                var capabilities = if (hideUidPlus && line.contains("CAPABILITY",true))
                    line.replace(Regex(" UIDPLUS\\b",RegexOption.IGNORE_CASE),"") else line
                if (modSeq != null && capabilities.contains("CAPABILITY IMAP4rev1",true))
                    capabilities = capabilities.replace("IMAP4rev1",if (qresync) "IMAP4rev1 CONDSTORE ENABLE QRESYNC" else "IMAP4rev1 CONDSTORE ENABLE")
                if (dropCloseCount > droppedCloses.get() && capabilities.contains("CAPABILITY IMAP4rev1",true))
                    capabilities = capabilities.replace("IMAP4rev1","IMAP4rev1 UNSELECT")
                if (modSeq != null && capabilities.startsWith("* STATUS ",true) && capabilities.endsWith(")"))
                    capabilities = capabilities.dropLast(1) + " HIGHESTMODSEQ ${modSeq.get()})"
                if (modSeq != null && line.startsWith("* OK [UIDVALIDITY ",true)) {
                    output.write("* OK [HIGHESTMODSEQ ${modSeq.get()}] state\r\n".toByteArray())
                    if (qresync && vanished != null) output.write("* VANISHED (EARLIER) $vanished\r\n".toByteArray())
                }
                val altered=pattern.replace(capabilities) {match -> replacements.incrementAndGet();match.groupValues[1]+"0"}
                output.write((altered+"\r\n").toByteArray(StandardCharsets.ISO_8859_1));output.flush()
            }
        } catch (_: java.io.IOException) { /* A test connection has closed. */ }
        finally {runCatching {client.close()};runCatching {server.close()}}
    }
    override fun close() {listener.close();sockets.forEach {runCatching {it.close()}}}
}
