package ac.answer.mailisle

import org.assertj.core.api.Assertions.assertThat
import org.junit.jupiter.api.Test
import org.mockito.Mockito.*

class ConversationContentTest {
    private val cache = mock(MailCache::class.java)
    private val mail = mock(MailService::class.java)
    private val accounts = mock(AccountRepository::class.java)
    private val service = ConversationService(accounts,mock(GatewayRegistry::class.java),cache,mail)
    private val summary = MessageSummary("imap-message","account","个人","me@example.test","INBOX","主题",MailAddress("sender","sender@example.test"),1,false)
    @Test fun `old incoming cache is refreshed once and current content is reused`() {
        val old = MessageDetail(summary,emptyList(),emptyList(),"旧正文","<p>无样式旧缓存</p>",emptyList())
        val fresh = old.copy(bodyHtml="<p style='color:red'>新原文</p>",contentVersion=MAIL_CONTENT_VERSION)
        val entry = CachedMail("id","conversation",summary,false,emptyList(),false,old)
        `when`(cache.get("owner","id",includeParticipantMetadata=false)).thenReturn(entry)
        `when`(cache.get("owner","id",includeDetail=false,includeParticipantMetadata=false)).thenReturn(entry.copy(detail=null))
        `when`(mail.detail("owner","imap-message")).thenReturn(fresh)
        val contact = ConversationKeys.contact("sender@example.test")
        val result = service.detail("owner",contact,"id",markSeen=false)
        assertThat(result.bodyHtml).contains("color:red")
        verify(mail).detail("owner","imap-message")
        verify(cache).cacheDetail("owner","id",result,updateSummary=false)
        `when`(cache.get("owner","id",includeParticipantMetadata=false)).thenReturn(entry.copy(detail=result))
        `when`(cache.get("owner","id",includeDetail=false,includeParticipantMetadata=false)).thenReturn(entry.copy(detail=null))
        clearInvocations(cache)
        assertThat(service.detail("owner",contact,"id")).isEqualTo(result)
        verify(cache).get("owner","id",includeDetail=false,includeParticipantMetadata=false)
        verify(cache).get("owner","id",includeParticipantMetadata=false)
        verifyNoMoreInteractions(cache)
        verify(mail,times(1)).detail("owner","imap-message")
        verifyNoInteractions(accounts)
    }
    @Test fun `stored outgoing content is available before it has a provider locator`() {
        val local = MessageDetail(summary,emptyList(),emptyList(),"待服务商归档的正文",null,emptyList())
        val entry = CachedMail("id","conversation",summary.copy(outgoing=true,to=listOf(summary.from)),true,emptyList(),false,local)
        `when`(cache.get("owner","id",includeParticipantMetadata=false)).thenReturn(entry)
        `when`(cache.get("owner","id",includeDetail=false,includeParticipantMetadata=false)).thenReturn(entry.copy(detail=null))
        assertThat(service.detail("owner",ConversationKeys.contact("sender@example.test"),"id").bodyText).isEqualTo(local.bodyText)
        verifyNoInteractions(mail)
    }
    @Test fun `opening cached unread content still confirms Seen before updating the cache`() {
        val unread = summary.copy(unread=true)
        val body = MessageDetail(unread,emptyList(),emptyList(),"缓存正文",null,emptyList(),contentVersion=MAIL_CONTENT_VERSION)
        val entry = CachedMail("id","conversation",unread,false,emptyList(),false,body)
        `when`(cache.get("owner","id",includeParticipantMetadata=false)).thenReturn(entry)
        `when`(cache.get("owner","id",includeDetail=false,includeParticipantMetadata=false)).thenReturn(entry.copy(detail=null))
        `when`(cache.flags("owner","id",unread=false)).thenReturn(unread.copy(unread=false))

        val result = service.detail("owner",ConversationKeys.contact("sender@example.test"),"id")

        assertThat(result.summary.unread).isFalse()
        val order = inOrder(mail,cache)
        order.verify(mail).seen("owner","imap-message",true)
        order.verify(cache).flags("owner","id",unread=false)
    }
    @Test fun `an unavailable provider does not erase readable old cached content`() {
        val old = MessageDetail(summary,emptyList(),emptyList(),"保留的旧正文",null,emptyList())
        `when`(cache.get("owner","id",includeParticipantMetadata=false)).thenReturn(CachedMail("id","conversation",summary,false,emptyList(),false,old))
        `when`(cache.get("owner","id",includeDetail=false,includeParticipantMetadata=false))
            .thenReturn(CachedMail("id","conversation",summary,false,emptyList(),false))
        `when`(mail.detail("owner","imap-message")).thenThrow(ApiException(502,"暂时离线"))
        val result = service.detail("owner",ConversationKeys.contact("sender@example.test"),"id",markSeen=false)
        assertThat(result.bodyText).isEqualTo("保留的旧正文")
        assertThat(result.contentVersion).isZero()
    }

}
