package ac.answer.mailisle

import jakarta.mail.Flags
import jakarta.mail.Folder
import jakarta.mail.Message
import org.eclipse.angus.mail.imap.AppendUID
import org.eclipse.angus.mail.imap.IMAPFolder
import org.assertj.core.api.Assertions.assertThatThrownBy
import org.junit.jupiter.api.Test
import org.mockito.Mockito.*

class MailMoveSafetyTest {
    @Test fun `unsupported server never starts a copy or delete`() {
        val source=mock(IMAPFolder::class.java); val target=mock(Folder::class.java); val message=mock(Message::class.java)
        assertThatThrownBy { moveMessageToTrash(source,target,message,false,false) }.isInstanceOf(ApiException::class.java)
        verifyNoInteractions(source,target,message)
    }
    @Test fun `UIDPLUS verifies the copy then expunges only the selected UID`() {
        val source=mock(IMAPFolder::class.java); val target=mock(Folder::class.java); val message=mock(Message::class.java)
        `when`(source.copyUIDMessages(arrayOf(message),target)).thenReturn(arrayOf(AppendUID(10,20)))
        moveMessageToTrash(source,target,message,false,true)
        val order=inOrder(source,message)
        order.verify(source).copyUIDMessages(arrayOf(message),target)
        order.verify(message).setFlag(Flags.Flag.DELETED,true)
        order.verify(source).expunge(arrayOf(message))
        verify(source,never()).expunge()
    }
    @Test fun `missing destination UID preserves the source without flagging it deleted`() {
        val source=mock(IMAPFolder::class.java); val target=mock(Folder::class.java); val message=mock(Message::class.java)
        assertThatThrownBy { moveMessageToTrash(source,target,message,false,true) }.isInstanceOf(ApiException::class.java)
        verify(message,never()).setFlag(Flags.Flag.DELETED,true)
        verify(source,never()).expunge()
        verify(source,never()).expunge(arrayOf(message))
    }
}
