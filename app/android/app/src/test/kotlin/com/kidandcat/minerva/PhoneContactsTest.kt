package com.kidandcat.minerva

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PhoneContactsTest {
    @Test
    fun deduplicatesPhonesEmailsAddressesAndFallsBackDisplayName() {
        val entry = PhoneContactEntry(
            name = "   ",
            phones = listOf(" +34 600-11-22-33 ", "+34600112233", "   ", "(91) 555 00 11"),
            emails = listOf("Ana@Example.com", "ana@example.com", "work@example.com"),
            addresses = listOf("Calle Mayor 1\nMadrid", "calle mayor 1, madrid", "   "),
        )
        val cleaned = PhoneContactsFilter.deduplicateEntry(entry)
        assertEquals("Ana@Example.com", cleaned.name)
        assertEquals(listOf("+34 600-11-22-33", "(91) 555 00 11"), cleaned.phones)
        assertEquals(listOf("Ana@Example.com", "work@example.com"), cleaned.emails)
        assertEquals(listOf("Calle Mayor 1, Madrid"), cleaned.addresses)
    }

    @Test
    fun searchesWithDiacriticFoldingDigitPhonesMultiTokenAndRanking() {
        val entries = listOf(
            PhoneContactEntry(
                name = "Álvaro Pérez",
                phones = listOf("+34 (699) 88-77-66"),
                emails = listOf("alvaro@mail.com"),
                addresses = listOf("Calle Núñez de Balboa 15, Madrid"),
            ),
            PhoneContactEntry(
                name = "Elena Ruiz",
                phones = listOf("+34 612 34 56 78"),
                emails = listOf("elena@studio.es"),
                addresses = listOf("Diagonal 200, Barcelona"),
            ),
            PhoneContactEntry(
                name = "Elena Madrid Office",
                phones = listOf("91 123 45 67"),
                emails = listOf("office@studio.es"),
                addresses = listOf("Gran Vía 1, Madrid"),
            ),
            PhoneContactEntry(name = "  "), // empty entry ignored
        )

        // Diacritic folding.
        assertEquals(
            listOf("Álvaro Pérez"),
            PhoneContactsFilter.search(entries, "alvaro", 10).contacts.map { it.name },
        )
        assertEquals(
            listOf("Álvaro Pérez"),
            PhoneContactsFilter.search(entries, "nunez", 10).contacts.map { it.name },
        )

        // Digit-normalized phone lookup.
        assertEquals(
            listOf("Elena Ruiz"),
            PhoneContactsFilter.search(entries, "6123456", 10).contacts.map { it.name },
        )
        assertEquals(
            listOf("Álvaro Pérez"),
            PhoneContactsFilter.search(entries, "69988", 10).contacts.map { it.name },
        )

        // Email lookup.
        assertEquals(
            listOf("Elena Ruiz"),
            PhoneContactsFilter.search(entries, "elena@studio", 10).contacts.map { it.name },
        )

        // Ranking: name match ("Elena Madrid Office") beats address-only match ("Álvaro Pérez").
        val madrid = PhoneContactsFilter.search(entries, "madrid", 10)
        assertEquals(listOf("Elena Madrid Office", "Álvaro Pérez"), madrid.contacts.map { it.name })
        assertEquals(2, madrid.total)
        assertFalse(madrid.truncated)

        // Multi-token across fields.
        assertEquals(
            listOf("Elena Ruiz"),
            PhoneContactsFilter.search(entries, "elena barcelona", 10).contacts.map { it.name },
        )

        // Empty query sorts alphabetically and applies limit/truncated.
        val page = PhoneContactsFilter.search(entries, "   ", 2)
        assertEquals(listOf("Elena Madrid Office", "Elena Ruiz"), page.contacts.map { it.name })
        assertEquals(3, page.total)
        assertTrue(page.truncated)

        // toMap shape.
        val map = PhoneContactsFilter.toMap(page)
        assertEquals(3, map["total"])
        assertEquals(true, map["truncated"])
        @Suppress("UNCHECKED_CAST")
        val list = map["contacts"] as List<Map<String, Any>>
        assertEquals(2, list.size)
        assertEquals("Elena Madrid Office", list.first()["name"])
    }
}
