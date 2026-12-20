package com.kidandcat.minerva

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.provider.ContactsContract
import io.flutter.plugin.common.MethodChannel
import java.text.Normalizer
import java.util.Locale
import java.util.concurrent.Executors

data class PhoneContactEntry(
    val name: String,
    val phones: List<String> = emptyList(),
    val emails: List<String> = emptyList(),
    val addresses: List<String> = emptyList(),
)

data class PhoneContactsResult(
    val contacts: List<PhoneContactEntry>,
    val total: Int,
    val truncated: Boolean,
)

/** Pure filtering, deduplication, and formatting logic for phone contacts (JVM unit-testable). */
object PhoneContactsFilter {
    private val combiningMarksRe = Regex("\\p{InCombiningDiacriticalMarks}+")
    private val phoneSepRe = Regex("[\\s\\-().]")
    private val nonDigitRe = Regex("[^0-9]")
    private val phoneTokenRe = Regex("^[0-9+\\s\\-().]+$")
    private val wsRe = Regex("\\s+")
    private val lineBreaksRe = Regex("[\\r\\n]+")

    fun fold(s: String): String {
        val normalized = Normalizer.normalize(s, Normalizer.Form.NFD)
        return combiningMarksRe.replace(normalized, "").lowercase(Locale.ROOT)
    }

    fun digitsOnly(s: String): String = nonDigitRe.replace(s, "")

    fun phoneKey(s: String): String = phoneSepRe.replace(s.trim(), "")

    private fun cleanAddress(raw: String): String =
        wsRe.replace(lineBreaksRe.replace(raw.trim(), ", "), " ").trim().trimEnd(',')

    fun deduplicateEntry(entry: PhoneContactEntry): PhoneContactEntry {
        val seenPhones = LinkedHashSet<String>()
        val phones = mutableListOf<String>()
        for (raw in entry.phones) {
            val trimmed = raw.trim()
            if (trimmed.isEmpty()) continue
            val key = phoneKey(trimmed)
            if (key.isNotEmpty() && seenPhones.add(key)) phones.add(trimmed)
        }

        val seenEmails = LinkedHashSet<String>()
        val emails = mutableListOf<String>()
        for (raw in entry.emails) {
            val trimmed = raw.trim()
            if (trimmed.isEmpty()) continue
            val key = trimmed.lowercase(Locale.ROOT)
            if (seenEmails.add(key)) emails.add(trimmed)
        }

        val seenAddresses = LinkedHashSet<String>()
        val addresses = mutableListOf<String>()
        for (raw in entry.addresses) {
            val cleaned = cleanAddress(raw)
            if (cleaned.isEmpty()) continue
            val key = fold(cleaned)
            if (seenAddresses.add(key)) addresses.add(cleaned)
        }

        val rawName = entry.name.trim()
        val displayName = when {
            rawName.isNotEmpty() -> rawName
            emails.isNotEmpty() -> emails.first()
            phones.isNotEmpty() -> phones.first()
            else -> ""
        }

        return PhoneContactEntry(
            name = displayName,
            phones = phones,
            emails = emails,
            addresses = addresses,
        )
    }

    fun search(
        entries: List<PhoneContactEntry>,
        query: String,
        limit: Int,
    ): PhoneContactsResult {
        val safeLimit = limit.coerceAtLeast(1)
        val cleaned = entries
            .map(::deduplicateEntry)
            .filter {
                it.name.isNotEmpty() ||
                    it.phones.isNotEmpty() ||
                    it.emails.isNotEmpty() ||
                    it.addresses.isNotEmpty()
            }

        val trimmed = query.trim()
        if (trimmed.isEmpty()) {
            val sorted = cleaned.sortedBy { it.name.lowercase(Locale.ROOT) }
            val page = sorted.take(safeLimit)
            return PhoneContactsResult(
                contacts = page,
                total = sorted.size,
                truncated = sorted.size > page.size,
            )
        }

        val tokens = trimmed
            .split(wsRe)
            .filter { it.isNotEmpty() }
            .map { tok ->
                val digits = if (phoneTokenRe.matches(tok)) digitsOnly(tok) else ""
                fold(tok) to digits
            }

        val ranked = mutableListOf<Pair<Int, PhoneContactEntry>>()
        for (c in cleaned) {
            val fName = fold(c.name)
            val fEmails = c.emails.map(::fold)
            val fPhones = c.phones.map { fold(it) to digitsOnly(it) }
            val fAddresses = c.addresses.map(::fold)

            var allMatch = true
            var bestScore = 4
            for ((t, d) in tokens) {
                val tokScore = when {
                    fName == t -> 0
                    fName.startsWith(t) -> 1
                    fName.contains(t) -> 2
                    fPhones.any { (fp, dp) -> fp.contains(t) || (d.isNotEmpty() && dp.contains(d)) } -> 3
                    fEmails.any { it.contains(t) } -> 3
                    fAddresses.any { it.contains(t) } -> 4
                    else -> null
                }
                if (tokScore == null) {
                    allMatch = false
                    break
                }
                if (tokScore < bestScore) bestScore = tokScore
            }
            if (allMatch) ranked.add(bestScore to c)
        }

        ranked.sortWith(compareBy<Pair<Int, PhoneContactEntry>> { it.first }.thenBy { it.second.name.lowercase(Locale.ROOT) })
        val total = ranked.size
        val page = ranked.take(safeLimit).map { it.second }
        return PhoneContactsResult(
            contacts = page,
            total = total,
            truncated = total > page.size,
        )
    }

    fun toMap(res: PhoneContactsResult): Map<String, Any> = mapOf(
        "contacts" to res.contacts.map { entry ->
            mapOf(
                "name" to entry.name,
                "phones" to entry.phones,
                "emails" to entry.emails,
                "addresses" to entry.addresses,
            )
        },
        "total" to res.total,
        "truncated" to res.truncated,
    )
}

/** Queries Android's [ContactsContract] on a background thread when the desktop requests `phone_contacts`. */
class PhoneContacts(private val context: Context) {
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()

    private class Builder(var name: String = "") {
        val phones = mutableListOf<String>()
        val emails = mutableListOf<String>()
        val addresses = mutableListOf<String>()
    }

    fun searchAsync(query: String, limit: Int, result: MethodChannel.Result) {
        worker.execute {
            try {
                val res = queryContacts(query, limit)
                main.post { result.success(PhoneContactsFilter.toMap(res)) }
            } catch (_: SecurityException) {
                main.post {
                    result.error(
                        "permission_denied",
                        "Contacts permission is required on the phone. Allow Contacts in Android Settings > Apps > Minerva > Permissions and retry.",
                        null,
                    )
                }
            } catch (e: Exception) {
                main.post {
                    result.error("contacts", e.message ?: e.toString(), null)
                }
            }
        }
    }

    private fun queryContacts(query: String, limit: Int): PhoneContactsResult {
        val resolver = context.contentResolver
        val builders = LinkedHashMap<Long, Builder>()

        resolver.query(
            ContactsContract.Contacts.CONTENT_URI,
            arrayOf(
                ContactsContract.Contacts._ID,
                ContactsContract.Contacts.DISPLAY_NAME_PRIMARY,
            ),
            null,
            null,
            null,
        )?.use { cursor ->
            val idIdx = cursor.getColumnIndex(ContactsContract.Contacts._ID)
            val nameIdx = cursor.getColumnIndex(ContactsContract.Contacts.DISPLAY_NAME_PRIMARY)
            while (cursor.moveToNext()) {
                if (idIdx < 0) continue
                val id = cursor.getLong(idIdx)
                val name = if (nameIdx >= 0) cursor.getString(nameIdx).orEmpty() else ""
                builders[id] = Builder(name)
            }
        }

        val phoneMime = ContactsContract.CommonDataKinds.Phone.CONTENT_ITEM_TYPE
        val emailMime = ContactsContract.CommonDataKinds.Email.CONTENT_ITEM_TYPE
        val postalMime = ContactsContract.CommonDataKinds.StructuredPostal.CONTENT_ITEM_TYPE

        resolver.query(
            ContactsContract.Data.CONTENT_URI,
            arrayOf(
                ContactsContract.Data.CONTACT_ID,
                ContactsContract.Data.MIMETYPE,
                ContactsContract.Data.DATA1,
            ),
            "${ContactsContract.Data.MIMETYPE} IN (?, ?, ?)",
            arrayOf(phoneMime, emailMime, postalMime),
            null,
        )?.use { cursor ->
            val idIdx = cursor.getColumnIndex(ContactsContract.Data.CONTACT_ID)
            val mimeIdx = cursor.getColumnIndex(ContactsContract.Data.MIMETYPE)
            val dataIdx = cursor.getColumnIndex(ContactsContract.Data.DATA1)
            while (cursor.moveToNext()) {
                if (idIdx < 0 || mimeIdx < 0 || dataIdx < 0) continue
                val id = cursor.getLong(idIdx)
                val value = cursor.getString(dataIdx)?.trim().orEmpty()
                if (value.isEmpty()) continue
                val builder = builders.getOrPut(id) { Builder() }
                when (cursor.getString(mimeIdx)) {
                    phoneMime -> builder.phones.add(value)
                    emailMime -> builder.emails.add(value)
                    postalMime -> builder.addresses.add(value)
                }
            }
        }

        val entries = builders.values.map {
            PhoneContactEntry(
                name = it.name,
                phones = it.phones,
                emails = it.emails,
                addresses = it.addresses,
            )
        }
        return PhoneContactsFilter.search(entries, query, limit)
    }
}
