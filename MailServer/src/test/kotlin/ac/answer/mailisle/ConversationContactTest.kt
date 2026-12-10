package ac.answer.mailisle

import org.assertj.core.api.Assertions.assertThat
import org.junit.jupiter.api.Test
import org.mockito.Mockito.*

class ConversationContactTest {
    private val own = setOf("me@example.test","alias@example.test","second@example.test")
    private val incoming = MessageSummary("id","account","personal","me@example.test","INBOX","one",
        MailAddress("Alice","ALICE@example.test"),1,true,
        to=listOf(MailAddress("", "me@example.test")),cc=listOf(MailAddress("Bob","bob@example.test")))
    @Test fun `contact address ignores case and whitespace but never strips plus tags or dots`() {
        assertThat(ConversationKeys.contact(" ALICE@Example.Test ")).isEqualTo(ConversationKeys.contact("alice@example.test"))
        assertThat(ConversationKeys.contact("a.b@example.test")).isNotEqualTo(ConversationKeys.contact("ab@example.test"))
        assertThat(ConversationKeys.contact("a+tag@example.test")).isNotEqualTo(ConversationKeys.contact("a@example.test"))
    }
    @Test fun `incoming contact is sender even when subject recipients or source account change`() {
        val first=ConversationKeys.contacts(own,incoming)
        val next=ConversationKeys.contacts(own,incoming.copy(subject="two",accountId="other",cc=emptyList(),
            from=MailAddress("Alice"," ALICE@example.test ")))
        assertThat(first).containsExactly(MailAddress("Alice","alice@example.test"))
        assertThat(next).isEqualTo(first)
        assertThat(ConversationKeys.contacts(own,incoming.copy(from=MailAddress("Alice"," \t")))).isEmpty()
    }
    @Test fun `outgoing creates a contact for each recipient while excluding all owned aliases`() {
        val contacts=ConversationKeys.contacts(own,incoming.copy(outgoing=true,
            to=listOf(MailAddress("Alice"," Alice@example.test "),MailAddress(""," ALIAS@example.test ")),
            bcc=listOf(MailAddress("Alice again","ALICE@example.test"),MailAddress("","second@example.test"))))
        assertThat(contacts).containsExactly(MailAddress("Alice","alice@example.test"),MailAddress("Bob","bob@example.test"))
    }
    @Test fun `self addressed mail still has an address based contact`() {
        val contacts=ConversationKeys.contacts(own,incoming.copy(outgoing=true,to=listOf(MailAddress("","me@example.test")),cc=emptyList()))
        assertThat(contacts.single().email).isEqualTo("me@example.test")
    }
    @Test fun `a cached sent message still excludes its source address after an account rename`() {
        val sent = incoming.copy(outgoing=true,accountEmail="former@example.test",
            to=listOf(MailAddress("Former"," FORMER@example.test "),MailAddress("Alice","ALICE@example.test")),cc=emptyList())
        assertThat(ConversationKeys.contacts(own,sent)).containsExactly(MailAddress("Alice","alice@example.test"))
    }
    @Test fun `indexed candidates rebuild exactly the same contacts for every own-address set`() {
        val fixtures = listOf(
            incoming,
            incoming.copy(from=MailAddress("Alice"," \t")),
            incoming.copy(outgoing=true,to=listOf(MailAddress("Alice"," Alice@example.test "),MailAddress(""," ALIAS@example.test ")),
                bcc=listOf(MailAddress("Alice again","ALICE@example.test"),MailAddress("","second@example.test"))),
            incoming.copy(outgoing=true,to=listOf(MailAddress("","me@example.test")),cc=emptyList()),
            incoming.copy(outgoing=true,to=emptyList(),cc=emptyList()),
            incoming.copy(outgoing=true,to=listOf(MailAddress("Blank"," ")),cc=emptyList()),
            incoming.copy(outgoing=true,accountEmail="former@example.test",
                to=listOf(MailAddress("Former"," FORMER@example.test "),MailAddress("Alice","ALICE@example.test")),cc=emptyList()),
        )
        for (summary in fixtures) for (addresses in listOf(own,emptySet(),setOf("alice@example.test"))) {
            val rebuilt = ConversationKeys.contacts(addresses,summary.outgoing,ConversationKeys.candidateContacts(summary))
                .map { MailAddress(it.name,it.email) }
            assertThat(rebuilt).describedAs("%s with %s",summary,addresses)
                .isEqualTo(ConversationKeys.contacts(addresses,summary))
        }
    }
    @Test fun `latest incoming account is preferred while latest outgoing still drives list preview`() {
        val source = org.springframework.jdbc.datasource.DriverManagerDataSource(
            "jdbc:h2:mem:contact_list_${java.util.UUID.randomUUID()};MODE=MySQL;DB_CLOSE_DELAY=-1","sa","")
        org.springframework.jdbc.datasource.init.ResourceDatabasePopulator(
            org.springframework.core.io.ClassPathResource("schema.sql")).execute(source)
        val jdbc = org.springframework.jdbc.core.JdbcTemplate(source)
        val mapper = com.fasterxml.jackson.module.kotlin.jacksonObjectMapper()
        val sentSummary=incoming.copy(accountId="second",accountEmail="second@example.test",subject="new outgoing",receivedAt=11,
            outgoing=true,to=listOf(incoming.from.copy(name="")),cc=emptyList())
        // id, account, legacy conversation, summary
        val rows = listOf(
            listOf("b","second","legacy-b",sentSummary),
            listOf("a","account","legacy-a",incoming.copy(receivedAt=10)),
            listOf("d","account","legacy-older",incoming.copy(receivedAt=10)),
            listOf("c","account","legacy-a",incoming.copy(receivedAt=9,unread=false)),
        )
        for ((id,account,conversation,summary) in rows) {
            summary as MessageSummary
            jdbc.update("""INSERT INTO mail_cache(id,owner_id,account_id,conversation_id,received_at,summary_json,outgoing,participants_json)
                VALUES(?,?,?,?,?,?,?,'[]')""",id,"owner",account,conversation,summary.receivedAt,mapper.writeValueAsString(summary),summary.outgoing)
        }
        val cache=MailCache(jdbc,mapper)
        assertThat(cache.indexMissingContacts()).isEqualTo(4)
        val service=ConversationService(mock(AccountRepository::class.java),mock(GatewayRegistry::class.java),cache,mock(MailService::class.java))
        val contact=service.list("owner").single()
        assertThat(contact.accountId).isEqualTo("account")
        assertThat(contact.accountIds).containsExactly("second","account")
        assertThat(contact.lastSubject).isEqualTo("new outgoing")
        assertThat(contact.title).isEqualTo("Alice")
        assertThat(contact.lastOutgoing).isTrue()
        assertThat(contact.unreadCount).isEqualTo(2)
        assertThat(contact.messageCount).isEqualTo(4)
        assertThat(contact.legacyConversationIds["second"]).containsExactly("legacy-b")
        assertThat(contact.legacyConversationIds["account"]).containsExactly("legacy-a","legacy-older")
    }

}
