package com.example.communication_super_app.smscrypto

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * What an encrypted SMS tells the user while the secure section is locked.
 * A handshake request prompts the unlock that lets the sender send the first
 * message. Only the complete message packet gets the new-message card.
 */
class SecureSmsInboxArrivalTest {
    private val members = Members()
    private val established = handshake(members)

    @Test
    fun `a handshake request asks to establish a channel`() {
        assertEquals(SecureSmsInbox.Arrival.CONNECT, SecureSmsInbox.arrival(established.initWire))
        assertNull(SecureSmsInbox.arrival(established.initWire.take(153)))
    }

    @Test
    fun `the answer to our request means our message can go`() {
        assertEquals(SecureSmsInbox.Arrival.READY_TO_SEND, SecureSmsInbox.arrival(established.responseWire))
    }

    @Test
    fun `a message is something to read`() {
        val wire = established.alice.send("سلام").wire
        assertEquals(SecureSmsInbox.Arrival.MESSAGE, SecureSmsInbox.arrival(wire))
    }

    @Test
    fun `a receipt says nothing`() {
        val receipt = established.alice.seal(Payload.seen(1, 1), control = true).wire
        assertNull(SecureSmsInbox.arrival(receipt))
    }

    @Test
    fun `deletion controls never raise a message notification`() {
        for (payload in listOf(Payload.deleteRequest(1, 0), Payload.deleted(1, 0))) {
            assertNull(SecureSmsInbox.arrival(established.alice.seal(payload, control = true).wire))
        }
    }

    @Test
    fun `anything that is not ours says nothing`() {
        assertNull(SecureSmsInbox.arrival("سلام"))
        assertNull(SecureSmsInbox.arrival("#E:not-base64!"))
    }
}
