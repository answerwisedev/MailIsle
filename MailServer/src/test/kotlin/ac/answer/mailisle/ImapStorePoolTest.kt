package ac.answer.mailisle

import jakarta.mail.Store
import org.assertj.core.api.Assertions.assertThat
import org.junit.jupiter.api.Test
import org.mockito.Mockito.*

class ImapStorePoolTest {
    private fun connected()=mock(Store::class.java).also { `when`(it.isConnected).thenReturn(true) }

    @Test fun `limited proxy reuses one login but evicts it before another account connects`() {
        val pool=ImapStorePool(singleSharedSlot=true)
        val first=connected(); val second=connected()
        try {
            assertThat(pool.checkin("a","credential",first)).isTrue()
            assertThat(pool.checkout("a","credential")).isSameAs(first)
            assertThat(pool.checkin("a","credential",first)).isTrue()
            // Even identical credentials must never cross application mailbox identities.
            assertThat(pool.checkout("b","credential")).isNull()
            verify(first).close()
            assertThat(pool.checkin("b","credential",second)).isTrue()
            assertThat(pool.checkout("b","credential")).isSameAs(second)
        } finally { pool.close() }
    }

    @Test fun `shared slot rejects an extra idle store and discards changed or expired logins`() {
        var now=0L
        val pool=ImapStorePool(idleMs=100,now={now},singleSharedSlot=true)
        val first=connected(); val extra=connected()
        try {
            assertThat(pool.checkin("a","old",first)).isTrue()
            assertThat(pool.checkin("b","other",extra)).isFalse()
            assertThat(pool.checkout("a","new")).isNull()
            verify(first).close()
            assertThat(pool.checkin("a","new",extra)).isTrue()
            now=101
            assertThat(pool.checkout("a","new")).isNull()
            verify(extra).close()
        } finally { pool.close() }
    }
}
