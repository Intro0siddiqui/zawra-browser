#include "config.h"
#include "Z_IDBStore.h"

#include "IDBCursorInfo.h"
#include "IDBGetAllRecordsData.h"
#include "IDBGetAllResult.h"
#include "IDBGetRecordData.h"
#include "IDBGetResult.h"
#include "IDBIterateCursorData.h"
#include "IDBKeyData.h"
#include "IDBTransactionInfo.h"
#include "IDBSerialization.h"
#include "IDBValue.h"
#include "IndexKey.h"
#include "IndexedDB.h"
#include "Logging.h"
#include "ThreadSafeDataBuffer.h"
#include <algorithm>
#include <cstdio>
#include <tuple>
#include <wtf/Lock.h>
#include <wtf/text/StringBuilder.h>
#include <wtf/TZoneMallocInlines.h>
#include <wtf/StdLibExtras.h>

static void checkIdbResult(const char* op, int32_t rc)
{
    if (rc != 0)
        fprintf(stderr, "[ZAWRA-IDB] %s failed with rc=%d\n", op, rc);
}

extern "C" {
    int32_t Z_IDBStore_Put(const uint8_t* key, size_t key_len, const uint8_t* value, size_t value_len);
    int32_t Z_IDBStore_Get(const uint8_t* key, size_t key_len, uint8_t** out_ptr, size_t* out_len);
    int32_t Z_IDBStore_Delete(const uint8_t* key, size_t key_len);
    int32_t Z_IDBStore_ScanPrefix(const uint8_t* prefix, size_t prefix_len, uint8_t* out_buf, size_t out_buf_len);
    int32_t Z_IDBStore_ScanPrefix_Dynamic(const uint8_t* prefix, size_t prefix_len, uint8_t** out_ptr, size_t* out_len);
    int32_t Z_IDBStore_Clear();
    int32_t Z_Storage_Flush();
    void Z_Free_Buffer(uint8_t* ptr, size_t len);
}

namespace WebCore {
namespace IDBServer {

using enum WebCore::ExceptionCode;

WTF_MAKE_TZONE_ALLOCATED_IMPL(Z_IDBStore);

static const uint64_t maxGeneratorValue = 0x20000000000000;

static uint64_t hashIdentifier(const IDBDatabaseIdentifier& identifier)
{
    // Key the database by origin as well as name: same-named databases from
    // different origins must not share keys in the binarystore.
    WTF::StringBuilder materialBuilder;
    materialBuilder.append(identifier.origin().clientOrigin.databaseIdentifier());
    materialBuilder.append('|');
    materialBuilder.append(identifier.origin().topOrigin.databaseIdentifier());
    materialBuilder.append('|');
    materialBuilder.append(identifier.databaseName());
    String material = materialBuilder.toString();
    auto utf8 = material.utf8();
    uint64_t hash = 5381;
    for (size_t i = 0; i < utf8.length(); ++i)
        hash = ((hash << 5) + hash) + static_cast<uint8_t>(utf8.data()[i]);
    return hash;
}

static Vector<uint8_t> idbRegistryKey(const IDBDatabaseIdentifier& identifier)
{
    // Key format (shared with the FFI enumeration reader -- do not change):
    // "zawra_idb_registry:" + topOrigin + "|" + clientOrigin + "|" + databaseName
    static const char prefix[] = "zawra_idb_registry:";
    Vector<uint8_t> key;
    key.append(std::span { reinterpret_cast<const uint8_t*>(prefix), sizeof(prefix) - 1 });
    auto appendUTF8 = [&key](const String& value) {
        auto utf8 = value.utf8();
        if (utf8.length())
            key.append(std::span { reinterpret_cast<const uint8_t*>(utf8.data()), utf8.length() });
    };
    appendUTF8(identifier.origin().topOrigin.databaseIdentifier());
    key.append(static_cast<uint8_t>('|'));
    appendUTF8(identifier.origin().clientOrigin.databaseIdentifier());
    key.append(static_cast<uint8_t>('|'));
    appendUTF8(identifier.databaseName());
    return key;
}

// Per-transaction undo journal, keyed by (backing store instance,
// transaction identifier). The header for this overlay must match the stock
// IDBBackingStore layout, so the journal cannot be a member; it lives in
// this translation unit instead and is keyed by `this`, which is removed in
// the destructor and in deleteBackingStore(). An entry records the value a
// key held before its transaction first touched it (std::nullopt = the key
// did not exist), in first-touch order; abortTransaction() replays in
// reverse. Entries are created lazily on the first journaled write for a
// transaction, so methods reached without beginTransaction() still journal.
struct Z_IDBJournalEntry {
    Vector<uint8_t> key;
    std::optional<Vector<uint8_t>> priorValue;
};

static Lock s_idbTransactionJournalsLock;
static HashMap<const Z_IDBStore*, HashMap<IDBResourceIdentifier, Vector<Z_IDBJournalEntry>>> s_idbTransactionJournals;

static Vector<Z_IDBJournalEntry>& journalForTransactionLocked(const Z_IDBStore* store, const IDBResourceIdentifier& transactionIdentifier)
{
    auto& journals = s_idbTransactionJournals.ensure(store, [] { return HashMap<IDBResourceIdentifier, Vector<Z_IDBJournalEntry>>(); }).iterator->value;
    return journals.ensure(transactionIdentifier, [] { return Vector<Z_IDBJournalEntry>(); }).iterator->value;
}

static void removeStoreJournals(const Z_IDBStore* store)
{
    Locker locker { s_idbTransactionJournalsLock };
    s_idbTransactionJournals.remove(store);
}

static Vector<Z_IDBJournalEntry> takeTransactionJournal(const Z_IDBStore* store, const IDBResourceIdentifier& transactionIdentifier)
{
    Locker locker { s_idbTransactionJournalsLock };
    auto it = s_idbTransactionJournals.find(store);
    if (it == s_idbTransactionJournals.end())
        return { };
    auto journal = it->value.take(transactionIdentifier);
    if (it->value.isEmpty())
        s_idbTransactionJournals.remove(store);
    return journal;
}

static void journalPriorValue(const Z_IDBStore* store, const IDBResourceIdentifier& transactionIdentifier, std::span<const uint8_t> keySpan)
{
    {
        Locker locker { s_idbTransactionJournalsLock };
        auto& journal = journalForTransactionLocked(store, transactionIdentifier);
        for (auto& entry : journal) {
            if (entry.key.size() == keySpan.size() && std::equal(entry.key.begin(), entry.key.end(), keySpan.begin()))
                return;
        }
    }

    Z_IDBJournalEntry entry;
    entry.key.append(keySpan);

    uint8_t* outPtr = nullptr;
    size_t outLen = 0;
    if (Z_IDBStore_Get(keySpan.data(), keySpan.size(), &outPtr, &outLen) == 0) {
        Vector<uint8_t> priorValue;
        if (outPtr && outLen)
            priorValue.append(std::span<const uint8_t> { outPtr, outLen });
        entry.priorValue = WTF::move(priorValue);
    }
    if (outPtr)
        Z_Free_Buffer(outPtr, outLen);

    Locker locker { s_idbTransactionJournalsLock };
    auto& journal = journalForTransactionLocked(store, transactionIdentifier);
    for (auto& existing : journal) {
        if (existing.key.size() == keySpan.size() && std::equal(existing.key.begin(), existing.key.end(), keySpan.begin()))
            return;
    }
    journal.append(WTF::move(entry));
}

static IDBError journaledPut(const Z_IDBStore* store, const IDBResourceIdentifier& transactionIdentifier, std::span<const uint8_t> keySpan, std::span<const uint8_t> valueSpan)
{
    journalPriorValue(store, transactionIdentifier, keySpan);
    if (Z_IDBStore_Put(keySpan.data(), keySpan.size(), valueSpan.data(), valueSpan.size()) != 0)
        return IDBError { UnknownError, "Failed to write IndexedDB record"_s };
    return IDBError { };
}

static IDBError journaledDelete(const Z_IDBStore* store, const IDBResourceIdentifier& transactionIdentifier, std::span<const uint8_t> keySpan)
{
    journalPriorValue(store, transactionIdentifier, keySpan);
    if (Z_IDBStore_Delete(keySpan.data(), keySpan.size()) != 0)
        return IDBError { UnknownError, "Failed to delete IndexedDB record"_s };
    return IDBError { };
}

static bool keyMatchesRange(const IDBKeyData& key, const IDBKeyRangeData& range)
{
    if (range.isExactlyOneKey())
        return key == range.lowerKey;
    return range.containsKey(key);
}

static Vector<IDBKeyData> extractIndexKeys(const IDBIndexInfo& indexInfo, const IndexKey& idxKey)
{
    if (indexInfo.multiEntry())
        return idxKey.multiEntry();
    Vector<IDBKeyData> keys;
    auto oneKey = idxKey.asOneKey();
    if (oneKey.isValid())
        keys.append(WTF::move(oneKey));
    return keys;
}

void Z_IDBStore::writeU64(Vector<uint8_t>& buf, uint64_t val)
{
    for (int i = 0; i < 8; ++i) {
        buf.append(static_cast<uint8_t>(val & 0xFF));
        val >>= 8;
    }
}

void Z_IDBStore::writeU32(Vector<uint8_t>& buf, uint32_t val)
{
    for (int i = 0; i < 4; ++i) {
        buf.append(static_cast<uint8_t>(val & 0xFF));
        val >>= 8;
    }
}

Vector<uint8_t> Z_IDBStore::packU64(uint64_t val)
{
    Vector<uint8_t> buf;
    writeU64(buf, val);
    return buf;
}

Vector<uint8_t> Z_IDBStore::packU32(uint32_t val)
{
    Vector<uint8_t> buf;
    writeU32(buf, val);
    return buf;
}

uint64_t Z_IDBStore::readU64(const uint8_t*& data, const uint8_t* end)
{
    if (data + 8 > end)
        return 0;
    uint64_t val = 0;
    for (int i = 0; i < 8; ++i)
        val |= static_cast<uint64_t>(data[i]) << (i * 8);
    data += 8;
    return val;
}

uint32_t Z_IDBStore::readU32(const uint8_t*& data, const uint8_t* end)
{
    if (data + 4 > end)
        return 0;
    uint32_t val = 0;
    for (int i = 0; i < 4; ++i)
        val |= static_cast<uint32_t>(data[i]) << (i * 8);
    data += 4;
    return val;
}

Vector<uint8_t> Z_IDBStore::makeKey(uint8_t type) const
{
    Vector<uint8_t> key;
    writeU64(key, m_databaseID);
    key.append(type);
    return key;
}

Vector<uint8_t> Z_IDBStore::makeKeyWithOS(uint8_t type, uint64_t osID) const
{
    Vector<uint8_t> key;
    writeU64(key, m_databaseID);
    key.append(type);
    writeU64(key, osID);
    return key;
}

Vector<uint8_t> Z_IDBStore::makeKeyWithOSAndIndex(uint8_t type, uint64_t osID, uint64_t indexID) const
{
    Vector<uint8_t> key;
    writeU64(key, m_databaseID);
    key.append(type);
    writeU64(key, osID);
    writeU64(key, indexID);
    return key;
}

Z_IDBStore::Z_IDBStore(const IDBDatabaseIdentifier& identifier)
    : m_identifier(identifier)
    , m_databaseID(hashIdentifier(identifier))
{
}

Z_IDBStore::~Z_IDBStore()
{
    removeStoreJournals(this);
}

IDBError Z_IDBStore::getOrEstablishDatabaseInfo(IDBDatabaseInfo& info)
{
    LOG(IndexedDB, "Z_IDBStore::getOrEstablishDatabaseInfo");

    if (m_databaseInfo) {
        info = *m_databaseInfo;
        return IDBError { };
    }

    auto metaKey = makeKey(0x01);
    uint8_t* outPtr = nullptr;
    size_t outLen = 0;

    if (Z_IDBStore_Get(metaKey.span().data(), metaKey.size(), &outPtr, &outLen) == 0 && outPtr && outLen > 0) {
        const uint8_t* data = outPtr;
        const uint8_t* end = outPtr + outLen;

        uint64_t version = readU64(data, end);
        uint64_t maxIndexID = readU64(data, end);
        uint64_t maxObjectStoreID = readU64(data, end);
        m_maxIndexID = maxIndexID;
        m_maxObjectStoreID = maxObjectStoreID;

        m_databaseInfo = makeUnique<IDBDatabaseInfo>(m_identifier.databaseName(), version, maxIndexID);

        Z_Free_Buffer(outPtr, outLen);
    } else {
        if (outPtr)
            Z_Free_Buffer(outPtr, outLen);
        m_databaseInfo = makeUnique<IDBDatabaseInfo>(m_identifier.databaseName(), 0, 0);

        auto metaKey = makeKey(0x01);
        Vector<uint8_t> val;
        writeU64(val, 0ULL);
        writeU64(val, 0ULL);
        writeU64(val, 0ULL);
        checkIdbResult("Z_IDBStore_Put(meta-init)", Z_IDBStore_Put(metaKey.span().data(), metaKey.size(), val.span().data(), val.size()));
    }

    auto osPrefix = makeKey(0x02);
    uint8_t* osScanBuf = nullptr;
    size_t osScanBufLen = 0;
    int32_t scanResult = Z_IDBStore_ScanPrefix_Dynamic(osPrefix.span().data(), osPrefix.size(), &osScanBuf, &osScanBufLen);
    if (scanResult == 0 && osScanBuf) {
        const uint8_t* sdata = osScanBuf;
        const uint8_t* send = osScanBuf + osScanBufLen;
        while (sdata + 4 <= send) {
            uint32_t klen = readU32(sdata, send);
            if (!klen || sdata + klen > send)
                break;
            const uint8_t* keyStart = sdata;
            sdata += klen;
            if (sdata + 4 > send)
                break;
            uint32_t vlen = readU32(sdata, send);
            if (!vlen || sdata + vlen > send)
                break;
            const uint8_t* vdata = sdata;
            sdata += vlen;

            const uint8_t* vptr = vdata;
            const uint8_t* vend = vdata + vlen;

            uint64_t osID = readU64(vptr, vend);
            uint32_t nameLen = readU32(vptr, vend);
            String osName;
            if (nameLen && vptr + nameLen <= vend) {
                osName = String::fromUTF8(std::span { reinterpret_cast<const char*>(vptr), static_cast<size_t>(nameLen) });
                vptr += nameLen;
            }
            std::optional<IDBKeyPath> keyPath;
            if (vptr + 4 <= vend) {
                uint32_t kpLen = readU32(vptr, vend);
                if (kpLen && vptr + kpLen <= vend) {
                    deserializeIDBKeyPath(std::span { vptr, static_cast<size_t>(kpLen) }, keyPath);
                    vptr += kpLen;
                }
            }
            bool autoInc = (vptr < vend) ? (*vptr++ != 0) : false;

            IDBObjectStoreInfo osInfo(IDBObjectStoreIdentifier(osID), osName, WTF::move(keyPath), autoInc);
            m_databaseInfo->addExistingObjectStore(osInfo);
            m_objectStoreInfoCache.set(IDBObjectStoreIdentifier(osID), WTF::move(osInfo));
            m_maxObjectStoreID = std::max(m_maxObjectStoreID, osID);
        }
        Z_Free_Buffer(osScanBuf, osScanBufLen);
    }

    // Reload index metadata (0x04) written by addIndex(); without this,
    // indexes vanish on reopen while their records remain.
    auto idxPrefix = makeKey(0x04);
    uint8_t* idxPtr = nullptr;
    size_t idxLen = 0;
    if (Z_IDBStore_ScanPrefix_Dynamic(idxPrefix.span().data(), idxPrefix.size(), &idxPtr, &idxLen) == 0 && idxPtr) {
        const uint8_t* sdata = idxPtr;
        const uint8_t* send = idxPtr + idxLen;
        while (sdata + 4 <= send) {
            uint32_t klen = readU32(sdata, send);
            if (!klen || sdata + klen > send)
                break;
            sdata += klen;
            if (sdata + 4 > send)
                break;
            uint32_t vlen = readU32(sdata, send);
            if (!vlen || sdata + vlen > send)
                break;
            const uint8_t* vptr = sdata;
            const uint8_t* vend = sdata + vlen;
            sdata += vlen;

            uint64_t indexID = readU64(vptr, vend);
            uint64_t osID = readU64(vptr, vend);
            uint32_t nameLen = readU32(vptr, vend);
            String idxName;
            if (nameLen && vptr + nameLen <= vend) {
                idxName = String::fromUTF8(std::span { reinterpret_cast<const char*>(vptr), static_cast<size_t>(nameLen) });
                vptr += nameLen;
            }
            std::optional<IDBKeyPath> keyPath;
            if (vptr + 4 <= vend) {
                uint32_t kpLen = readU32(vptr, vend);
                if (kpLen && vptr + kpLen <= vend) {
                    deserializeIDBKeyPath(std::span { vptr, static_cast<size_t>(kpLen) }, keyPath);
                    vptr += kpLen;
                }
            }
            bool unique = (vptr < vend) ? (*vptr++ != 0) : false;
            bool multiEntry = (vptr < vend) ? (*vptr++ != 0) : false;

            if (auto* osInfo = m_databaseInfo->infoForExistingObjectStore(IDBObjectStoreIdentifier(osID))) {
                IDBIndexInfo idxInfo(IDBIndexIdentifier(indexID), IDBObjectStoreIdentifier(osID), idxName, keyPath ? WTF::move(*keyPath) : IDBKeyPath(), unique, multiEntry);
                osInfo->addExistingIndex(idxInfo);
                m_maxIndexID = std::max(m_maxIndexID, indexID);
                m_databaseInfo->setMaxIndexID(m_maxIndexID);
            }
        }
        Z_Free_Buffer(idxPtr, idxLen);
    }

    info = *m_databaseInfo;
    return IDBError { };
}

uint64_t Z_IDBStore::databaseVersion()
{
    return m_databaseInfo ? m_databaseInfo->version() : 0;
}

void Z_IDBStore::persistDatabaseMeta()
{
    if (!m_databaseInfo)
        return;
    auto metaKey = makeKey(0x01);
    Vector<uint8_t> val;
    writeU64(val, m_databaseInfo->version());
    writeU64(val, m_maxIndexID);
    writeU64(val, m_maxObjectStoreID);
    checkIdbResult("Z_IDBStore_Put(meta-save)", Z_IDBStore_Put(metaKey.span().data(), metaKey.size(), val.span().data(), val.size()));

    auto registryKey = idbRegistryKey(m_identifier);
    auto versionVal = packU64(m_databaseInfo->version());
    checkIdbResult("Z_IDBStore_Put(registry)", Z_IDBStore_Put(registryKey.span().data(), registryKey.size(), versionVal.span().data(), versionVal.size()));
}

IDBError Z_IDBStore::beginTransaction(const IDBTransactionInfo& info)
{
    LOG(IndexedDB, "Z_IDBStore::beginTransaction");
    if (info.mode() == IDBTransactionMode::Versionchange)
        m_pendingVersionChange.set(info.identifier(), info.newVersion());
    else if (info.mode() == IDBTransactionMode::Readwrite)
        m_writeTransactions.set(info.identifier(), true);
    return IDBError { };
}

IDBError Z_IDBStore::abortTransaction(const IDBResourceIdentifier& transactionIdentifier)
{
    LOG(IndexedDB, "Z_IDBStore::abortTransaction");
    // Roll back every journaled write in reverse first-touch order: restore
    // the prior value, or delete the key if it did not exist before this
    // transaction. Direct FFI calls are intentional here -- going through
    // journaledPut/journaledDelete would journal the rollback itself.
    auto journal = takeTransactionJournal(this, transactionIdentifier);
    bool hadJournal = !journal.isEmpty();
    for (size_t i = journal.size(); i > 0; --i) {
        auto& entry = journal[i - 1];
        if (entry.priorValue)
            checkIdbResult("Z_IDBStore_Put(abort-restore)", Z_IDBStore_Put(entry.key.span().data(), entry.key.size(), entry.priorValue->span().data(), entry.priorValue->size()));
        else
            checkIdbResult("Z_IDBStore_Delete(abort-restore)", Z_IDBStore_Delete(entry.key.span().data(), entry.key.size()));
    }
    m_pendingVersionChange.remove(transactionIdentifier);
    m_writeTransactions.remove(transactionIdentifier);
    if (hadJournal) {
        checkIdbResult("Z_Storage_Flush", Z_Storage_Flush());
        if (m_databaseInfo) {
            // The in-memory database info is not journaled (object stores /
            // indexes added or removed above still exist there). Rebuild it
            // from the rolled-back keys so the next getOrEstablishDatabaseInfo
            // reflects the pre-transaction schema instead of cached state.
            m_databaseInfo = nullptr;
            m_objectStoreInfoCache.clear();
            m_maxObjectStoreID = 0;
            m_maxIndexID = 0;
            IDBDatabaseInfo reloadedInfo;
            (void)getOrEstablishDatabaseInfo(reloadedInfo);
        }
    }
    return IDBError { };
}

IDBError Z_IDBStore::commitTransaction(const IDBResourceIdentifier& transactionIdentifier)
{
    LOG(IndexedDB, "Z_IDBStore::commitTransaction");
    // Discard the undo journal; the writes it recorded are already applied.
    bool hadJournal = !takeTransactionJournal(this, transactionIdentifier).isEmpty();
    // Persist the new version on versionchange commit; UniqueIDBDatabase
    // only updates its own copy, so without this every reopen re-runs upgrade.
    uint64_t pendingVersion = m_pendingVersionChange.take(transactionIdentifier);
    if (pendingVersion && m_databaseInfo) {
        m_databaseInfo->setVersion(pendingVersion);
        persistDatabaseMeta();
    }
    bool wasWriteTransaction = m_writeTransactions.take(transactionIdentifier);
    if (wasWriteTransaction || pendingVersion || hadJournal) {
        // Durability: the NetworkProcess never flushes on exit (the
        // UIProcess flush truncates the shared WAL), so write SSTs now,
        // while this process is alive, before acknowledging the commit.
        checkIdbResult("Z_Storage_Flush", Z_Storage_Flush());
    }
    return IDBError { };
}

IDBError Z_IDBStore::createObjectStore(const IDBResourceIdentifier& transactionIdentifier, const IDBObjectStoreInfo& info)
{
    LOG(IndexedDB, "Z_IDBStore::createObjectStore - %s", info.name().utf8().data());

    ASSERT(m_databaseInfo);
    if (m_databaseInfo->hasObjectStore(info.name()))
        return IDBError { ConstraintError };

    auto keyPathBuffer = serializeIDBKeyPath(info.keyPath());

    Vector<uint8_t> val;
    writeU64(val, info.identifier().toRawValue());
    auto nameUTF8 = info.name().utf8();
    writeU32(val, nameUTF8.length());
    val.append(std::span { reinterpret_cast<const uint8_t*>(nameUTF8.data()), nameUTF8.length() });
    if (keyPathBuffer) {
        auto span = keyPathBuffer->span();
        writeU32(val, span.size());
        val.append(span);
    } else {
        writeU32(val, 0);
    }
    val.append(static_cast<uint8_t>(info.autoIncrement() ? 1 : 0));

    auto key = makeKeyWithOS(0x02, info.identifier().toRawValue());
    if (auto err = journaledPut(this, transactionIdentifier, key.span(), val.span()); !err.isNull())
        return err;

    auto genKey = makeKeyWithOS(0x07, info.identifier().toRawValue());
    auto genVal = packU64(0ULL);
    if (auto err = journaledPut(this, transactionIdentifier, genKey.span(), genVal.span()); !err.isNull())
        return err;

    m_databaseInfo->addExistingObjectStore(info);
    m_objectStoreInfoCache.set(info.identifier(), info);
    m_maxObjectStoreID = std::max(m_maxObjectStoreID, info.identifier().toRawValue());

    return IDBError { };
}

IDBError Z_IDBStore::deleteObjectStore(const IDBResourceIdentifier& transactionIdentifier, IDBObjectStoreIdentifier objectStoreIdentifier)
{
    LOG(IndexedDB, "Z_IDBStore::deleteObjectStore - %" PRIu64, objectStoreIdentifier.toRawValue());

    ASSERT(m_databaseInfo);
    auto* osInfo = m_databaseInfo->infoForExistingObjectStore(objectStoreIdentifier);
    if (!osInfo)
        return IDBError { ConstraintError };

    uint64_t rawOSID = objectStoreIdentifier.toRawValue();
    auto metaKey = makeKeyWithOS(0x02, rawOSID);
    if (auto err = journaledDelete(this, transactionIdentifier, metaKey.span()); !err.isNull())
        return err;

    auto genKey = makeKeyWithOS(0x07, rawOSID);
    if (auto err = journaledDelete(this, transactionIdentifier, genKey.span()); !err.isNull())
        return err;

    auto deletePrefixEntries = [&](const Vector<uint8_t>& prefix) -> IDBError {
        uint8_t* scanBuf = nullptr;
        size_t scanBufLen = 0;
        if (Z_IDBStore_ScanPrefix_Dynamic(prefix.span().data(), prefix.size(), &scanBuf, &scanBufLen) != 0) {
            if (scanBuf)
                Z_Free_Buffer(scanBuf, scanBufLen);
            return IDBError { UnknownError, "Failed to scan object store entries for deletion"_s };
        }
        if (!scanBuf || !scanBufLen) {
            if (scanBuf)
                Z_Free_Buffer(scanBuf, scanBufLen);
            return IDBError { };
        }
        const uint8_t* sdata = scanBuf;
        const uint8_t* send = scanBuf + scanBufLen;
        IDBError err;
        while (sdata + 4 <= send) {
            uint32_t klen = readU32(sdata, send);
            if (!klen || klen > static_cast<size_t>(send - sdata))
                break;
            err = journaledDelete(this, transactionIdentifier, std::span<const uint8_t> { sdata, static_cast<size_t>(klen) });
            if (!err.isNull())
                break;
            sdata += klen;
            if (sdata + 4 > send)
                break;
            uint32_t vlen = readU32(sdata, send);
            if (vlen > static_cast<size_t>(send - sdata))
                break;
            sdata += vlen;
        }
        Z_Free_Buffer(scanBuf, scanBufLen);
        return err;
    };

    if (auto err = deletePrefixEntries(makeKeyWithOS(0x03, rawOSID)); !err.isNull())
        return err;
    if (auto err = deletePrefixEntries(makeKeyWithOS(0x04, rawOSID)); !err.isNull())
        return err;
    if (auto err = deletePrefixEntries(makeKeyWithOS(0x05, rawOSID)); !err.isNull())
        return err;

    m_databaseInfo->deleteObjectStore(objectStoreIdentifier);
    m_objectStoreInfoCache.remove(objectStoreIdentifier);

    return IDBError { };
}

IDBError Z_IDBStore::renameObjectStore(const IDBResourceIdentifier& transactionIdentifier, IDBObjectStoreIdentifier objectStoreIdentifier, const String& newName)
{
    LOG(IndexedDB, "Z_IDBStore::renameObjectStore - %" PRIu64, objectStoreIdentifier.toRawValue());

    ASSERT(m_databaseInfo);
    auto* info = m_databaseInfo->infoForExistingObjectStore(objectStoreIdentifier);
    if (!info)
        return IDBError { ConstraintError };

    m_databaseInfo->renameObjectStore(objectStoreIdentifier, newName);

    auto metaKey = makeKeyWithOS(0x02, objectStoreIdentifier.toRawValue());
    auto* updatedInfo = m_databaseInfo->infoForExistingObjectStore(objectStoreIdentifier);
    if (!updatedInfo)
        return IDBError { UnknownError };

    auto keyPathBuffer = serializeIDBKeyPath(updatedInfo->keyPath());
    Vector<uint8_t> val;
    writeU64(val, updatedInfo->identifier().toRawValue());
    auto nameUTF8 = newName.utf8();
    writeU32(val, nameUTF8.length());
    val.append(std::span { reinterpret_cast<const uint8_t*>(nameUTF8.data()), nameUTF8.length() });
    if (keyPathBuffer) {
        auto span = keyPathBuffer->span();
        writeU32(val, span.size());
        val.append(span);
    } else {
        writeU32(val, 0);
    }
    val.append(static_cast<uint8_t>(updatedInfo->autoIncrement() ? 1 : 0));

    if (auto err = journaledPut(this, transactionIdentifier, metaKey.span(), val.span()); !err.isNull())
        return err;

    auto it = m_objectStoreInfoCache.find(objectStoreIdentifier);
    if (it != m_objectStoreInfoCache.end()) {
        it->value.rename(newName);
    }

    return IDBError { };
}

IDBError Z_IDBStore::clearObjectStore(const IDBResourceIdentifier& transactionIdentifier, IDBObjectStoreIdentifier objectStoreIdentifier)
{
    LOG(IndexedDB, "Z_IDBStore::clearObjectStore - %" PRIu64, objectStoreIdentifier.toRawValue());

    auto clearPrefixEntries = [&](const Vector<uint8_t>& prefix) -> IDBError {
        uint8_t* scanBuf = nullptr;
        size_t scanBufLen = 0;
        if (Z_IDBStore_ScanPrefix_Dynamic(prefix.span().data(), prefix.size(), &scanBuf, &scanBufLen) != 0) {
            if (scanBuf)
                Z_Free_Buffer(scanBuf, scanBufLen);
            return IDBError { UnknownError, "Failed to scan entries while clearing object store"_s };
        }
        if (!scanBuf || !scanBufLen) {
            if (scanBuf)
                Z_Free_Buffer(scanBuf, scanBufLen);
            return IDBError { };
        }
        const uint8_t* sdata = scanBuf;
        const uint8_t* send = scanBuf + scanBufLen;
        IDBError err;
        while (sdata + 4 <= send) {
            uint32_t klen = readU32(sdata, send);
            if (!klen || klen > static_cast<size_t>(send - sdata))
                break;
            err = journaledDelete(this, transactionIdentifier, std::span<const uint8_t> { sdata, static_cast<size_t>(klen) });
            if (!err.isNull())
                break;
            sdata += klen;
            if (sdata + 4 > send)
                break;
            uint32_t vlen = readU32(sdata, send);
            if (vlen > static_cast<size_t>(send - sdata))
                break;
            sdata += vlen;
        }
        Z_Free_Buffer(scanBuf, scanBufLen);
        return err;
    };

    if (auto err = clearPrefixEntries(makeKeyWithOS(0x03, objectStoreIdentifier.toRawValue())); !err.isNull())
        return err;
    if (auto err = clearPrefixEntries(makeKeyWithOS(0x05, objectStoreIdentifier.toRawValue())); !err.isNull())
        return err;

    return IDBError { };
}

IDBError Z_IDBStore::addIndex(const IDBResourceIdentifier& transactionIdentifier, const IDBIndexInfo& info)
{
    LOG(IndexedDB, "Z_IDBStore::addIndex");

    ASSERT(m_databaseInfo);
    auto* osInfo = m_databaseInfo->infoForExistingObjectStore(info.objectStoreIdentifier());
    if (!osInfo)
        return IDBError { ConstraintError };

    auto keyPathBuffer = serializeIDBKeyPath(info.keyPath());

    Vector<uint8_t> val;
    writeU64(val, info.identifier().toRawValue());
    writeU64(val, info.objectStoreIdentifier().toRawValue());
    auto nameUTF8 = info.name().utf8();
    writeU32(val, nameUTF8.length());
    val.append(std::span { reinterpret_cast<const uint8_t*>(nameUTF8.data()), nameUTF8.length() });
    if (keyPathBuffer) {
        auto span = keyPathBuffer->span();
        writeU32(val, span.size());
        val.append(span);
    } else {
        writeU32(val, 0);
    }
    val.append(static_cast<uint8_t>(info.unique() ? 1 : 0));
    val.append(static_cast<uint8_t>(info.multiEntry() ? 1 : 0));

    auto key = makeKeyWithOSAndIndex(0x04, info.objectStoreIdentifier().toRawValue(), info.identifier().toRawValue());
    if (auto err = journaledPut(this, transactionIdentifier, key.span(), val.span()); !err.isNull())
        return err;

    osInfo->addExistingIndex(info);
    m_databaseInfo->setMaxIndexID(info.identifier().toRawValue());
    m_maxIndexID = std::max(m_maxIndexID, info.identifier().toRawValue());

    return IDBError { };
}

void Z_IDBStore::revertAddIndex(const IDBResourceIdentifier& transactionIdentifier, IDBObjectStoreIdentifier objectStoreIdentifier, IDBIndexIdentifier indexIdentifier)
{
    LOG(IndexedDB, "Z_IDBStore::revertAddIndex");
    deleteIndex(transactionIdentifier, objectStoreIdentifier, indexIdentifier);
}

IDBError Z_IDBStore::deleteIndex(const IDBResourceIdentifier& transactionIdentifier, IDBObjectStoreIdentifier objectStoreIdentifier, IDBIndexIdentifier indexIdentifier)
{
    LOG(IndexedDB, "Z_IDBStore::deleteIndex");

    ASSERT(m_databaseInfo);
    auto* osInfo = m_databaseInfo->infoForExistingObjectStore(objectStoreIdentifier);
    if (!osInfo)
        return IDBError { ConstraintError };

    auto* idxInfo = osInfo->infoForExistingIndex(indexIdentifier);
    if (!idxInfo)
        return IDBError { ConstraintError };

    uint64_t rawOSID = objectStoreIdentifier.toRawValue();
    uint64_t rawIdxID = indexIdentifier.toRawValue();

    auto metaKey = makeKeyWithOSAndIndex(0x04, rawOSID, rawIdxID);
    if (auto err = journaledDelete(this, transactionIdentifier, metaKey.span()); !err.isNull())
        return err;

    auto idxRecPrefix = makeKeyWithOSAndIndex(0x05, rawOSID, rawIdxID);
    uint8_t* idxRecScanBuf = nullptr;
    size_t idxRecScanBufLen = 0;
    if (Z_IDBStore_ScanPrefix_Dynamic(idxRecPrefix.span().data(), idxRecPrefix.size(), &idxRecScanBuf, &idxRecScanBufLen) != 0) {
        if (idxRecScanBuf)
            Z_Free_Buffer(idxRecScanBuf, idxRecScanBufLen);
        return IDBError { UnknownError, "Failed to scan index records for deletion"_s };
    }
    if (idxRecScanBuf && idxRecScanBufLen) {
        const uint8_t* sdata = idxRecScanBuf;
        const uint8_t* send = idxRecScanBuf + idxRecScanBufLen;
        IDBError err;
        while (sdata + 4 <= send) {
            uint32_t klen = readU32(sdata, send);
            if (!klen || klen > static_cast<size_t>(send - sdata))
                break;
            err = journaledDelete(this, transactionIdentifier, std::span<const uint8_t> { sdata, static_cast<size_t>(klen) });
            if (!err.isNull())
                break;
            sdata += klen;
            if (sdata + 4 > send)
                break;
            uint32_t vlen = readU32(sdata, send);
            if (vlen > static_cast<size_t>(send - sdata))
                break;
            sdata += vlen;
        }
        Z_Free_Buffer(idxRecScanBuf, idxRecScanBufLen);
        if (!err.isNull())
            return err;
    } else if (idxRecScanBuf) {
        Z_Free_Buffer(idxRecScanBuf, idxRecScanBufLen);
    }

    osInfo->deleteIndex(indexIdentifier);

    return IDBError { };
}

IDBError Z_IDBStore::renameIndex(const IDBResourceIdentifier& transactionIdentifier, IDBObjectStoreIdentifier objectStoreIdentifier, IDBIndexIdentifier indexIdentifier, const String& newName)
{
    LOG(IndexedDB, "Z_IDBStore::renameIndex");

    ASSERT(m_databaseInfo);
    auto* osInfo = m_databaseInfo->infoForExistingObjectStore(objectStoreIdentifier);
    if (!osInfo)
        return IDBError { ConstraintError };

    auto* idxInfo = osInfo->infoForExistingIndex(indexIdentifier);
    if (!idxInfo)
        return IDBError { ConstraintError };

    idxInfo->rename(newName);

    auto keyPathBuffer = serializeIDBKeyPath(idxInfo->keyPath());
    Vector<uint8_t> val;
    writeU64(val, idxInfo->identifier().toRawValue());
    writeU64(val, idxInfo->objectStoreIdentifier().toRawValue());
    auto nameUTF8 = newName.utf8();
    writeU32(val, nameUTF8.length());
    val.append(std::span { reinterpret_cast<const uint8_t*>(nameUTF8.data()), nameUTF8.length() });
    if (keyPathBuffer) {
        auto span = keyPathBuffer->span();
        writeU32(val, span.size());
        val.append(span);
    } else {
        writeU32(val, 0);
    }
    val.append(static_cast<uint8_t>(idxInfo->unique() ? 1 : 0));
    val.append(static_cast<uint8_t>(idxInfo->multiEntry() ? 1 : 0));

    auto key = makeKeyWithOSAndIndex(0x04, objectStoreIdentifier.toRawValue(), indexIdentifier.toRawValue());
    if (auto err = journaledPut(this, transactionIdentifier, key.span(), val.span()); !err.isNull())
        return err;

    return IDBError { };
}

IDBError Z_IDBStore::keyExistsInObjectStore(const IDBResourceIdentifier&, IDBObjectStoreIdentifier objectStoreIdentifier, const IDBKeyData& keyData, bool& keyExists)
{
    LOG(IndexedDB, "Z_IDBStore::keyExistsInObjectStore");

    auto keyBuffer = serializeIDBKeyData(keyData);
    if (!keyBuffer)
        return IDBError { UnknownError, "Unable to serialize key"_s };

    auto span = keyBuffer->span();
    Vector<uint8_t> fullKey;
    writeU64(fullKey, m_databaseID);
    fullKey.append(0x03);
    writeU64(fullKey, objectStoreIdentifier.toRawValue());
    fullKey.append(span);

    uint8_t* outPtr = nullptr;
    size_t outLen = 0;
    if (Z_IDBStore_Get(fullKey.span().data(), fullKey.size(), &outPtr, &outLen) == 0 && outPtr && outLen > 0) {
        keyExists = true;
        Z_Free_Buffer(outPtr, outLen);
    } else {
        keyExists = false;
        if (outPtr)
            Z_Free_Buffer(outPtr, outLen);
    }

    return IDBError { };
}

IDBError Z_IDBStore::deleteIndexEntriesForPrimaryKeyRange(const IDBResourceIdentifier& transactionIdentifier, uint64_t objectStoreIdentifier, const IDBKeyRangeData& primaryKeyRange)
{
    auto idxOSPrefix = makeKeyWithOS(0x05, objectStoreIdentifier);
    uint8_t* scanBuf = nullptr;
    size_t scanBufLen = 0;
    if (Z_IDBStore_ScanPrefix_Dynamic(idxOSPrefix.span().data(), idxOSPrefix.size(), &scanBuf, &scanBufLen) != 0) {
        if (scanBuf)
            Z_Free_Buffer(scanBuf, scanBufLen);
        return IDBError { UnknownError, "Failed to scan index records for cleanup"_s };
    }
    if (!scanBuf || !scanBufLen) {
        if (scanBuf)
            Z_Free_Buffer(scanBuf, scanBufLen);
        return IDBError { };
    }

    const uint8_t* sdata = scanBuf;
    const uint8_t* send = scanBuf + scanBufLen;
    IDBError err;
    while (sdata + 4 <= send) {
        uint32_t klen = readU32(sdata, send);
        if (!klen || klen > static_cast<size_t>(send - sdata))
            break;

        const uint8_t* keyStart = sdata;
        sdata += klen;

        if (sdata + 4 > send)
            break;
        uint32_t vlen = readU32(sdata, send);
        if (vlen > static_cast<size_t>(send - sdata))
            break;
        sdata += vlen;

        // 0x05 key layout: (dbID u64, 0x05, osID u64) [idxOSPrefix] +
        // (indexID u64, u32le indexKeyLen, indexKeyBytes, primaryKeyBytes).
        if (klen <= idxOSPrefix.size() + 8 + 4)
            continue;
        const uint8_t* suffix = keyStart + idxOSPrefix.size() + 8;
        const uint8_t* suffixEnd = keyStart + klen;
        uint32_t indexKeyLen = readU32(suffix, suffixEnd);
        if (!indexKeyLen || indexKeyLen > static_cast<size_t>(suffixEnd - suffix))
            continue;
        suffix += indexKeyLen;

        size_t primaryKeyLen = static_cast<size_t>(suffixEnd - suffix);
        if (!primaryKeyLen)
            continue;

        IDBKeyData primaryKey;
        if (!deserializeIDBKeyData(std::span { suffix, primaryKeyLen }, primaryKey))
            continue;

        if (keyMatchesRange(primaryKey, primaryKeyRange)) {
            err = journaledDelete(this, transactionIdentifier, std::span<const uint8_t> { keyStart, static_cast<size_t>(klen) });
            if (!err.isNull())
                break;
        }
    }

    Z_Free_Buffer(scanBuf, scanBufLen);
    return err;
}

IDBError Z_IDBStore::deleteRange(const IDBResourceIdentifier& transactionIdentifier, IDBObjectStoreIdentifier objectStoreIdentifier, const IDBKeyRangeData& range)
{
    LOG(IndexedDB, "Z_IDBStore::deleteRange");

    auto recPrefix = makeKeyWithOS(0x03, objectStoreIdentifier.toRawValue());
    uint8_t* scanBuf = nullptr;
    size_t scanBufLen = 0;
    if (Z_IDBStore_ScanPrefix_Dynamic(recPrefix.span().data(), recPrefix.size(), &scanBuf, &scanBufLen) != 0) {
        if (scanBuf)
            Z_Free_Buffer(scanBuf, scanBufLen);
        return IDBError { UnknownError, "Failed to scan object store records for deletion"_s };
    }
    if (!scanBuf || !scanBufLen) {
        if (scanBuf)
            Z_Free_Buffer(scanBuf, scanBufLen);
        return deleteIndexEntriesForPrimaryKeyRange(transactionIdentifier, objectStoreIdentifier.toRawValue(), range);
    }

    const uint8_t* sdata = scanBuf;
    const uint8_t* send = scanBuf + scanBufLen;
    IDBError err;
    while (sdata + 4 <= send) {
        uint32_t klen = readU32(sdata, send);
        if (!klen || klen > static_cast<size_t>(send - sdata))
            break;

        const uint8_t* keyStart = sdata;
        sdata += klen;

        if (sdata + 4 > send)
            break;
        uint32_t vlen = readU32(sdata, send);
        if (vlen > static_cast<size_t>(send - sdata))
            break;
        sdata += vlen;

        // Stored record keys are (dbID u64, 0x03, osID u64, serialized key),
        // so the IDB key starts after the full 17-byte prefix -- the same
        // recPrefix.size() offset scanObjectStoreRecords() uses.
        size_t keyDataOffset = recPrefix.size();
        size_t keyDataLen = klen > keyDataOffset ? klen - keyDataOffset : 0;
        if (keyDataLen > 0) {
            IDBKeyData storedKey;
            if (deserializeIDBKeyData(std::span { keyStart + keyDataOffset, static_cast<size_t>(keyDataLen) }, storedKey)) {
                if (keyMatchesRange(storedKey, range)) {
                    err = journaledDelete(this, transactionIdentifier, std::span<const uint8_t> { keyStart, static_cast<size_t>(klen) });
                    if (!err.isNull())
                        break;
                }
            }
        }
    }

    Z_Free_Buffer(scanBuf, scanBufLen);
    if (!err.isNull())
        return err;

    return deleteIndexEntriesForPrimaryKeyRange(transactionIdentifier, objectStoreIdentifier.toRawValue(), range);
}

IDBError Z_IDBStore::overwriteRecord(const IDBResourceIdentifier& transactionIdentifier, const IDBObjectStoreInfo& objectStoreInfo, const IDBKeyData& keyData, const IndexIDToIndexKeyMap& indexKeys, const IDBValue& value)
{
    LOG(IndexedDB, "Z_IDBStore::overwriteRecord");

    auto keyBuffer = serializeIDBKeyData(keyData);
    if (!keyBuffer)
        return IDBError { UnknownError, "Unable to serialize key"_s };

    auto keySpan = keyBuffer->span();
    Vector<uint8_t> fullKey;
    writeU64(fullKey, m_databaseID);
    fullKey.append(0x03);
    writeU64(fullKey, objectStoreInfo.identifier().toRawValue());
    fullKey.append(keySpan);

    // Unique secondary indexes: another record holding the same index key
    // is a ConstraintError. Stock backing stores enforce this here and
    // UniqueIDBDatabase relies on overwriteRecord returning the error.
    // Checked before any writes so a violation leaves no partial record.
    for (auto& entry : indexKeys) {
        auto indexIt = objectStoreInfo.indexMap().find(entry.key);
        if (indexIt == objectStoreInfo.indexMap().end() || !indexIt->value.unique())
            continue;

        auto keysToCheck = extractIndexKeys(indexIt->value, entry.value);
        for (auto& ik : keysToCheck) {
            Vector<std::tuple<IDBKeyData, IDBKeyData, ThreadSafeDataBuffer>> existing;
            auto err = scanIndexRecords(objectStoreInfo.identifier().toRawValue(), entry.key.toRawValue(), IDBKeyRangeData(ik), existing);
            if (!err.isNull())
                return err;
            for (auto& rec : existing) {
                if (std::get<1>(rec) != keyData)
                    return IDBError { ConstraintError, "Unique index constraint violated"_s };
            }
        }
    }

    // Remove any prior 0x05 index entries for this primary key after unique
    // validation succeeds and before writing the new record's index entries.
    if (auto err = deleteIndexEntriesForPrimaryKeyRange(transactionIdentifier, objectStoreInfo.identifier().toRawValue(), IDBKeyRangeData(keyData)); !err.isNull())
        return err;

    Vector<uint8_t> val;
    const auto* dataPtr = value.data().data();
    if (dataPtr) {
        writeU32(val, dataPtr->size());
        val.append(dataPtr->span());
    } else {
        writeU32(val, 0);
    }

    if (auto err = journaledPut(this, transactionIdentifier, fullKey.span(), val.span()); !err.isNull())
        return err;

    for (auto& entry : indexKeys) {
        auto indexIt = objectStoreInfo.indexMap().find(entry.key);
        if (indexIt == objectStoreInfo.indexMap().end())
            continue;

        uint64_t indexID = entry.key.toRawValue();
        auto keys = extractIndexKeys(indexIt->value, entry.value);

        for (auto& ik : keys) {
            auto idxKeyBuf = serializeIDBKeyData(ik);
            if (!idxKeyBuf)
                continue;
            auto idxKeySpan = idxKeyBuf->span();

            auto pkBuffer = serializeIDBKeyData(keyData);
            if (!pkBuffer)
                continue;
            auto pkSpan = pkBuffer->span();

            // Key layout: (dbID, 0x05, osID, indexID, u32le indexKeyLen,
            // indexKeyBytes, primaryKeyBytes). The primary-key suffix makes
            // equal index keys from different records distinct keys instead
            // of overwriting each other.
            Vector<uint8_t> idxFullKey;
            writeU64(idxFullKey, m_databaseID);
            idxFullKey.append(0x05);
            writeU64(idxFullKey, objectStoreInfo.identifier().toRawValue());
            writeU64(idxFullKey, indexID);
            writeU32(idxFullKey, idxKeySpan.size());
            idxFullKey.append(idxKeySpan);
            idxFullKey.append(pkSpan);

            Vector<uint8_t> idxVal;
            writeU32(idxVal, pkSpan.size());
            idxVal.append(pkSpan);

            if (auto err = journaledPut(this, transactionIdentifier, idxFullKey.span(), idxVal.span()); !err.isNull())
                return err;
        }
    }

    return IDBError { };
}

IDBError Z_IDBStore::getRecord(const IDBResourceIdentifier&, IDBObjectStoreIdentifier objectStoreIdentifier, const IDBKeyRangeData& keyRange, IDBGetRecordDataType type, IDBGetResult& outValue)
{
    LOG(IndexedDB, "Z_IDBStore::getRecord");

    auto* objectStoreInfo = m_databaseInfo ? m_databaseInfo->infoForExistingObjectStore(objectStoreIdentifier) : nullptr;

    Vector<std::tuple<IDBKeyData, IDBKeyData, ThreadSafeDataBuffer>> records;
    auto error = scanObjectStoreRecords(objectStoreIdentifier.toRawValue(), keyRange, records);
    if (!error.isNull())
        return error;

    if (records.isEmpty()) {
        outValue = IDBGetResult();
        return IDBError { };
    }

    const auto& storedKey = std::get<0>(records[0]);
    if (type == IDBGetRecordDataType::KeyOnly) {
        outValue = IDBGetResult(storedKey);
        return IDBError { };
    }

    outValue = IDBGetResult(storedKey, std::get<2>(records[0]), objectStoreInfo ? objectStoreInfo->keyPath() : std::nullopt);
    return IDBError { };
}

IDBError Z_IDBStore::getAllRecords(const IDBResourceIdentifier&, const IDBGetAllRecordsData& data, IDBGetAllResult& outValue)
{
    LOG(IndexedDB, "Z_IDBStore::getAllRecords");

    auto* objectStoreInfo = m_databaseInfo ? m_databaseInfo->infoForExistingObjectStore(data.objectStoreIdentifier) : nullptr;
    outValue = IDBGetAllResult(data.getAllType, objectStoreInfo ? objectStoreInfo->keyPath() : std::nullopt);

    if (data.indexIdentifier)
        return getAllRecordsForIndex(data, outValue);
    return getAllRecordsForObjectStore(data, outValue);
}

IDBError Z_IDBStore::getAllRecordsForObjectStore(const IDBGetAllRecordsData& data, IDBGetAllResult& outValue)
{
    Vector<std::tuple<IDBKeyData, IDBKeyData, ThreadSafeDataBuffer>> records;
    auto error = scanObjectStoreRecords(data.objectStoreIdentifier.toRawValue(), data.keyRangeData, records);
    if (!error.isNull())
        return error;

    for (auto& record : records) {
        auto& storedKey = std::get<0>(record);
        if (data.getAllType == IndexedDB::GetAllType::Keys) {
            outValue.addKey(IDBKeyData(storedKey));
        } else {
            // Client iterates keys.size() and injects keys[i] into keyPath
            // values, so Values/Records results must add keys too (stock
            // MemoryObjectStore::getAllRecords does the same).
            if (data.getAllType == IndexedDB::GetAllType::Records)
                outValue.addPrimaryKey(IDBKeyData(storedKey));
            outValue.addKey(IDBKeyData(storedKey));
            outValue.addValue(IDBValue(std::get<2>(record)));
        }

        if (data.count && ((data.getAllType == IndexedDB::GetAllType::Keys) ? outValue.keys().size() : outValue.values().size()) >= *data.count)
            break;
    }

    return IDBError { };
}

IDBError Z_IDBStore::getAllRecordsForIndex(const IDBGetAllRecordsData& data, IDBGetAllResult& outValue)
{
    Vector<std::tuple<IDBKeyData, IDBKeyData, ThreadSafeDataBuffer>> records;
    auto error = scanIndexRecords(data.objectStoreIdentifier.toRawValue(), data.indexIdentifier->toRawValue(), data.keyRangeData, records);
    if (!error.isNull())
        return error;

    for (auto& record : records) {
        auto& indexKey = std::get<0>(record);
        auto& primaryKey = std::get<1>(record);
        if (data.getAllType == IndexedDB::GetAllType::Keys) {
            outValue.addKey(IDBKeyData(primaryKey));
        } else {
            ThreadSafeDataBuffer valueBuffer;
            getObjectStoreValue(data.objectStoreIdentifier.toRawValue(), primaryKey, valueBuffer);
            if (data.getAllType == IndexedDB::GetAllType::Records) {
                outValue.addKey(IDBKeyData(indexKey));
                outValue.addPrimaryKey(IDBKeyData(primaryKey));
            } else {
                // Values: client injects keys[i] as primary key (stock
                // MemoryIndex::getAllRecords adds the primary key here).
                outValue.addKey(IDBKeyData(primaryKey));
            }
            outValue.addValue(IDBValue(WTF::move(valueBuffer)));
        }

        if (data.count && ((data.getAllType == IndexedDB::GetAllType::Keys) ? outValue.keys().size() : outValue.values().size()) >= *data.count)
            break;
    }

    return IDBError { };
}

IDBError Z_IDBStore::getIndexRecord(const IDBResourceIdentifier&, IDBObjectStoreIdentifier objectStoreIdentifier, IDBIndexIdentifier indexIdentifier, IndexedDB::IndexRecordType recordType, const IDBKeyRangeData& range, IDBGetResult& outValue)
{
    LOG(IndexedDB, "Z_IDBStore::getIndexRecord");

    auto* objectStoreInfo = m_databaseInfo ? m_databaseInfo->infoForExistingObjectStore(objectStoreIdentifier) : nullptr;

    Vector<std::tuple<IDBKeyData, IDBKeyData, ThreadSafeDataBuffer>> records;
    auto error = scanIndexRecords(objectStoreIdentifier.toRawValue(), indexIdentifier.toRawValue(), range, records);
    if (!error.isNull())
        return error;

    if (records.isEmpty()) {
        outValue = IDBGetResult();
        return IDBError { };
    }

    const auto& primaryKey = std::get<1>(records[0]);
    if (recordType == IndexedDB::IndexRecordType::Key) {
        outValue = IDBGetResult(primaryKey);
        return IDBError { };
    }

    ThreadSafeDataBuffer valueBuffer;
    getObjectStoreValue(objectStoreIdentifier.toRawValue(), primaryKey, valueBuffer);
    // Stock semantics (MemoryIndex::getResultForKeyRange): keyData is
    // the PRIMARY key; the client injects it into the store keyPath.
    outValue = IDBGetResult(primaryKey, IDBValue(valueBuffer), objectStoreInfo ? objectStoreInfo->keyPath() : std::nullopt);
    return IDBError { };
}

IDBError Z_IDBStore::getCount(const IDBResourceIdentifier&, IDBObjectStoreIdentifier objectStoreIdentifier, std::optional<IDBIndexIdentifier> indexIdentifier, const IDBKeyRangeData& range, uint64_t& outCount)
{
    LOG(IndexedDB, "Z_IDBStore::getCount");

    outCount = 0;

    Vector<std::tuple<IDBKeyData, IDBKeyData, ThreadSafeDataBuffer>> records;
    IDBError error;
    if (indexIdentifier)
        error = scanIndexRecords(objectStoreIdentifier.toRawValue(), indexIdentifier->toRawValue(), range, records);
    else
        error = scanObjectStoreRecords(objectStoreIdentifier.toRawValue(), range, records);
    if (!error.isNull())
        return error;

    outCount = static_cast<uint64_t>(records.size());
    return IDBError { };
}

IDBError Z_IDBStore::generateKeyNumber(const IDBResourceIdentifier& transactionIdentifier, IDBObjectStoreIdentifier objectStoreIdentifier, uint64_t& keyNumber)
{
    LOG(IndexedDB, "Z_IDBStore::generateKeyNumber");

    auto genKey = makeKeyWithOS(0x07, objectStoreIdentifier.toRawValue());

    uint8_t* outPtr = nullptr;
    size_t outLen = 0;
    if (Z_IDBStore_Get(genKey.span().data(), genKey.size(), &outPtr, &outLen) == 0 && outPtr && outLen >= 8) {
        const uint8_t* data = outPtr;
        const uint8_t* end = outPtr + outLen;
        uint64_t currentValue = readU64(data, end);
        if (currentValue + 1 > maxGeneratorValue) {
            Z_Free_Buffer(outPtr, outLen);
            return IDBError { ConstraintError, "Cannot generate new key value over 2^53 for object store operation"_s };
        }
        keyNumber = currentValue + 1;
        Z_Free_Buffer(outPtr, outLen);
    } else {
        if (outPtr)
            Z_Free_Buffer(outPtr, outLen);
        keyNumber = 1;
    }

    auto newVal = packU64(keyNumber);
    return journaledPut(this, transactionIdentifier, genKey.span(), newVal.span());
}

IDBError Z_IDBStore::revertGeneratedKeyNumber(const IDBResourceIdentifier& transactionIdentifier, IDBObjectStoreIdentifier objectStoreIdentifier, uint64_t keyNumber)
{
    LOG(IndexedDB, "Z_IDBStore::revertGeneratedKeyNumber");

    if (!keyNumber)
        return IDBError { };

    auto genKey = makeKeyWithOS(0x07, objectStoreIdentifier.toRawValue());
    auto newVal = packU64(keyNumber - 1);
    return journaledPut(this, transactionIdentifier, genKey.span(), newVal.span());
}

IDBError Z_IDBStore::maybeUpdateKeyGeneratorNumber(const IDBResourceIdentifier& transactionIdentifier, IDBObjectStoreIdentifier objectStoreIdentifier, double newKeyNumber)
{
    LOG(IndexedDB, "Z_IDBStore::maybeUpdateKeyGeneratorNumber");

    auto genKey = makeKeyWithOS(0x07, objectStoreIdentifier.toRawValue());

    uint8_t* outPtr = nullptr;
    size_t outLen = 0;
    uint64_t currentValue = 0;
    if (Z_IDBStore_Get(genKey.span().data(), genKey.size(), &outPtr, &outLen) == 0 && outPtr && outLen >= 8) {
        const uint8_t* data = outPtr;
        const uint8_t* end = outPtr + outLen;
        currentValue = readU64(data, end);
        Z_Free_Buffer(outPtr, outLen);
    } else if (outPtr) {
        Z_Free_Buffer(outPtr, outLen);
    }

    if (newKeyNumber <= currentValue)
        return IDBError { };

    uint64_t newVal = std::min(static_cast<uint64_t>(newKeyNumber), maxGeneratorValue);
    auto val = packU64(newVal);
    return journaledPut(this, transactionIdentifier, genKey.span(), val.span());
}


struct ZCursorState {
    WTF_DEPRECATED_MAKE_STRUCT_FAST_ALLOCATED(ZCursorState);
    explicit ZCursorState(const IDBCursorInfo& i) : info(i) { }
    IDBCursorInfo info;
    Vector<IDBKeyData> keys;
    Vector<IDBKeyData> primaryKeys;
    Vector<ThreadSafeDataBuffer> values;
    int64_t currentIndex { -1 };
    bool done { false };
};


IDBError Z_IDBStore::getObjectStoreValue(uint64_t objectStoreIdentifier, const IDBKeyData& primaryKey, ThreadSafeDataBuffer& outBuffer)
{
    auto pkBuffer = serializeIDBKeyData(primaryKey);
    if (!pkBuffer)
        return IDBError { UnknownError };

    auto pkSpan = pkBuffer->span();
    Vector<uint8_t> recFullKey;
    writeU64(recFullKey, m_databaseID);
    recFullKey.append(0x03);
    writeU64(recFullKey, objectStoreIdentifier);
    recFullKey.append(pkSpan);

    uint8_t* recOutPtr = nullptr;
    size_t recOutLen = 0;
    IDBError error;
    if (Z_IDBStore_Get(recFullKey.span().data(), recFullKey.size(), &recOutPtr, &recOutLen) == 0 && recOutPtr && recOutLen > 0) {
        const uint8_t* rdata = recOutPtr;
        const uint8_t* rend = recOutPtr + recOutLen;
        uint32_t recDataSize = readU32(rdata, rend);
        if (recDataSize && rdata + recDataSize <= rend) {
            outBuffer = ThreadSafeDataBuffer::copyData(std::span { rdata, static_cast<size_t>(recDataSize) });
        }
        Z_Free_Buffer(recOutPtr, recOutLen);
    } else if (recOutPtr) {
        Z_Free_Buffer(recOutPtr, recOutLen);
    }

    return IDBError { };
}

static void buildCursorRecords(Vector<std::tuple<IDBKeyData, IDBKeyData, ThreadSafeDataBuffer>>& records, Vector<IDBKeyData>& keys, Vector<IDBKeyData>& primaryKeys, Vector<ThreadSafeDataBuffer>& values)
{
    for (auto& rec : records) {
        keys.append(WTF::move(std::get<0>(rec)));
        primaryKeys.append(WTF::move(std::get<1>(rec)));
        values.append(WTF::move(std::get<2>(rec)));
    }
}

IDBError Z_IDBStore::scanObjectStoreRecords(uint64_t objectStoreIdentifier, const IDBKeyRangeData& range, Vector<std::tuple<IDBKeyData, IDBKeyData, ThreadSafeDataBuffer>>& outRecords)
{
    uint8_t* scanBuf = nullptr;
    size_t scanBufLen = 0;
    auto recPrefix = makeKeyWithOS(0x03, objectStoreIdentifier);
    if (Z_IDBStore_ScanPrefix_Dynamic(recPrefix.span().data(), recPrefix.size(), &scanBuf, &scanBufLen) != 0)
        return IDBError { };

    if (!scanBuf || !scanBufLen)
        return IDBError { };

    const uint8_t* sdata = scanBuf;
    const uint8_t* send = scanBuf + scanBufLen;

    while (sdata + 4 <= send) {
        uint32_t klen = readU32(sdata, send);
        if (!klen || sdata + klen > send)
            break;

        const uint8_t* storedFullKey = sdata;
        size_t storedFullKeyLen = klen;
        sdata += klen;

        if (sdata + 4 > send)
            break;
        uint32_t vlen = readU32(sdata, send);
        if (vlen > static_cast<size_t>(send - sdata))
            break;
        const uint8_t* vdata = sdata;
        sdata += vlen;

        size_t keyDataOffset = recPrefix.size();
        size_t keyDataLen = storedFullKeyLen > keyDataOffset ? storedFullKeyLen - keyDataOffset : 0;
        if (!keyDataLen)
            continue;

        IDBKeyData storedKey;
        if (!deserializeIDBKeyData(std::span { storedFullKey + keyDataOffset, static_cast<size_t>(keyDataLen) }, storedKey))
            continue;

        if (!keyMatchesRange(storedKey, range))
            continue;

        const uint8_t* valEnd = vdata + vlen;
        const uint8_t* valData = vdata;
        uint32_t dataSize = readU32(valData, valEnd);
        ThreadSafeDataBuffer valueBuffer;
        if (dataSize && valData + dataSize <= valEnd) {
            valueBuffer = ThreadSafeDataBuffer::copyData(std::span { valData, static_cast<size_t>(dataSize) });
        }

        outRecords.append({ IDBKeyData(storedKey), IDBKeyData(storedKey), valueBuffer });
    }

    std::sort(outRecords.begin(), outRecords.end(), [](const auto& a, const auto& b) { return std::get<0>(a) < std::get<0>(b); });

    Z_Free_Buffer(scanBuf, scanBufLen);
    return IDBError { };
}

IDBError Z_IDBStore::scanIndexRecords(uint64_t objectStoreIdentifier, uint64_t indexIdentifier, const IDBKeyRangeData& range, Vector<std::tuple<IDBKeyData, IDBKeyData, ThreadSafeDataBuffer>>& outRecords)
{
    uint8_t* scanBuf = nullptr;
    size_t scanBufLen = 0;
    auto idxRecPrefix = makeKeyWithOSAndIndex(0x05, objectStoreIdentifier, indexIdentifier);
    if (Z_IDBStore_ScanPrefix_Dynamic(idxRecPrefix.span().data(), idxRecPrefix.size(), &scanBuf, &scanBufLen) != 0) {
        if (scanBuf)
            Z_Free_Buffer(scanBuf, scanBufLen);
        return IDBError { UnknownError, "Failed to scan index records"_s };
    }

    if (!scanBuf || !scanBufLen) {
        if (scanBuf)
            Z_Free_Buffer(scanBuf, scanBufLen);
        return IDBError { };
    }

    const uint8_t* sdata = scanBuf;
    const uint8_t* send = scanBuf + scanBufLen;

    while (sdata + 4 <= send) {
        uint32_t klen = readU32(sdata, send);
        if (!klen || klen > static_cast<size_t>(send - sdata))
            break;

        const uint8_t* storedFullKey = sdata;
        size_t storedFullKeyLen = klen;
        sdata += klen;

        if (sdata + 4 > send)
            break;
        uint32_t vlen = readU32(sdata, send);
        if (vlen > static_cast<size_t>(send - sdata))
            break;
        sdata += vlen;

        // Key suffix after the prefix: u32le indexKeyLen, indexKeyBytes,
        // then primaryKeyBytes (the remainder of the key). The value still
        // carries a legacy copy of the primary key and is ignored.
        size_t keyDataOffset = idxRecPrefix.size();
        if (storedFullKeyLen <= keyDataOffset + 4)
            continue;
        const uint8_t* suffix = storedFullKey + keyDataOffset;
        const uint8_t* suffixEnd = storedFullKey + storedFullKeyLen;
        uint32_t indexKeyLen = readU32(suffix, suffixEnd);
        if (!indexKeyLen || indexKeyLen > static_cast<size_t>(suffixEnd - suffix))
            continue;

        IDBKeyData indexKey;
        if (!deserializeIDBKeyData(std::span { suffix, static_cast<size_t>(indexKeyLen) }, indexKey))
            continue;
        suffix += indexKeyLen;

        size_t primaryKeyLen = static_cast<size_t>(suffixEnd - suffix);
        if (!primaryKeyLen)
            continue;

        if (!keyMatchesRange(indexKey, range))
            continue;

        IDBKeyData primaryKey;
        if (!deserializeIDBKeyData(std::span { suffix, primaryKeyLen }, primaryKey))
            continue;

        ThreadSafeDataBuffer valueBuffer;
        outRecords.append({ WTF::move(indexKey), WTF::move(primaryKey), valueBuffer });
    }

    std::sort(outRecords.begin(), outRecords.end(), [](const auto& a, const auto& b) {
        if (std::get<0>(a) != std::get<0>(b))
            return std::get<0>(a) < std::get<0>(b);
        return std::get<1>(a) < std::get<1>(b);
    });

    Z_Free_Buffer(scanBuf, scanBufLen);
    return IDBError { };
}

IDBError Z_IDBStore::openCursor(const IDBResourceIdentifier&, const IDBCursorInfo& info, IDBGetResult& outResult)
{
    LOG(IndexedDB, "Z_IDBStore::openCursor");

    auto* objectStoreInfo = m_databaseInfo ? m_databaseInfo->infoForExistingObjectStore(info.objectStoreIdentifier()) : nullptr;

    auto cursorState = makeUnique<ZCursorState>(info);

    Vector<std::tuple<IDBKeyData, IDBKeyData, ThreadSafeDataBuffer>> records;
    IDBError error;
    if (info.cursorSource() == IndexedDB::CursorSource::Index) {
        error = scanIndexRecords(info.objectStoreIdentifier().toRawValue(), info.sourceIndexIdentifier()->toRawValue(), info.range(), records);
        if (!error.isNull())
            return error;
    } else {
        error = scanObjectStoreRecords(info.objectStoreIdentifier().toRawValue(), info.range(), records);
        if (!error.isNull())
            return error;
    }

    bool isForward = info.cursorDirection() == IndexedDB::CursorDirection::Next || info.cursorDirection() == IndexedDB::CursorDirection::Nextunique;

    // Keep records in ascending (key, primaryKey) order for every direction
    // (the scan helpers already return them sorted that way; sort again with
    // the primary-key tie-break so equal index keys keep a stable order).
    // Direction is expressed only by the starting index below and by
    // iterateCursor() stepping the index up (forward) or down (reverse).
    // Reversing the array here as well would double-reverse a 'prev' cursor:
    // it would start at the smallest key and iterate ascending.
    std::sort(records.begin(), records.end(), [](const auto& a, const auto& b) {
        if (std::get<0>(a) != std::get<0>(b))
            return std::get<0>(a) < std::get<0>(b);
        return std::get<1>(a) < std::get<1>(b);
    });

    buildCursorRecords(records, cursorState->keys, cursorState->primaryKeys, cursorState->values);

    if (cursorState->keys.isEmpty()) {
        cursorState->done = true;
        m_cursors.set(info.identifier(), WTF::move(cursorState));
        outResult = IDBGetResult();
        return IDBError { };
    }

    cursorState->currentIndex = isForward ? 0 : static_cast<int64_t>(cursorState->keys.size()) - 1;
    if (info.cursorDirection() == IndexedDB::CursorDirection::Prevunique) {
        while (cursorState->currentIndex > 0
            && cursorState->keys[cursorState->currentIndex - 1] == cursorState->keys[cursorState->currentIndex])
            --cursorState->currentIndex;
    }

    if (info.cursorType() == IndexedDB::CursorType::KeyOnly) {
        outResult = IDBGetResult(cursorState->keys[cursorState->currentIndex], cursorState->primaryKeys[cursorState->currentIndex]);
    } else {
        if (cursorState->values[cursorState->currentIndex].data()) {
            outResult = IDBGetResult(cursorState->keys[cursorState->currentIndex], cursorState->primaryKeys[cursorState->currentIndex], IDBValue(cursorState->values[cursorState->currentIndex]), objectStoreInfo ? objectStoreInfo->keyPath() : std::nullopt);
        } else if (info.cursorSource() == IndexedDB::CursorSource::Index) {
            ThreadSafeDataBuffer valueBuffer;
            getObjectStoreValue(info.objectStoreIdentifier().toRawValue(), cursorState->primaryKeys[cursorState->currentIndex], valueBuffer);
            cursorState->values[cursorState->currentIndex] = valueBuffer;
            outResult = IDBGetResult(cursorState->keys[cursorState->currentIndex], cursorState->primaryKeys[cursorState->currentIndex], IDBValue(valueBuffer), objectStoreInfo ? objectStoreInfo->keyPath() : std::nullopt);
        } else {
            outResult = IDBGetResult(cursorState->keys[cursorState->currentIndex], cursorState->primaryKeys[cursorState->currentIndex], IDBValue(ThreadSafeDataBuffer()), objectStoreInfo ? objectStoreInfo->keyPath() : std::nullopt);
        }
    }

    m_cursors.set(info.identifier(), WTF::move(cursorState));
    return IDBError { };
}

IDBError Z_IDBStore::iterateCursor(const IDBResourceIdentifier&, const IDBResourceIdentifier& cursorIdentifier, const IDBIterateCursorData& data, IDBGetResult& outResult)
{
    LOG(IndexedDB, "Z_IDBStore::iterateCursor");

    auto cursorIt = m_cursors.find(cursorIdentifier);
    if (cursorIt == m_cursors.end())
        return IDBError { UnknownError, "Cursor not found"_s };

    auto& cursor = *cursorIt->value;
    auto* objectStoreInfo = m_databaseInfo ? m_databaseInfo->infoForExistingObjectStore(cursor.info.objectStoreIdentifier()) : nullptr;

    if (cursor.done) {
        outResult = IDBGetResult();
        return IDBError { };
    }

    bool isForward = cursor.info.cursorDirection() == IndexedDB::CursorDirection::Next || cursor.info.cursorDirection() == IndexedDB::CursorDirection::Nextunique;
    bool isUnique = cursor.info.cursorDirection() == IndexedDB::CursorDirection::Nextunique || cursor.info.cursorDirection() == IndexedDB::CursorDirection::Prevunique;

    uint64_t advanceCount = data.count ? data.count : 1;

    // Records are stored ascending by (key, primaryKey). One step moves the
    // index in the travel direction; for unique cursors it then keeps moving
    // while the landed key duplicates the already-visited neighbour (the
    // previous index forward, the next index in reverse), so a step always
    // lands on the first record of the next distinct key in that direction.
    auto stepOne = [&]() -> bool {
        if (isForward)
            ++cursor.currentIndex;
        else
            --cursor.currentIndex;

        if (cursor.currentIndex < 0 || cursor.currentIndex >= static_cast<int64_t>(cursor.keys.size())) {
            cursor.done = true;
            return false;
        }

        if (isUnique) {
            if (isForward) {
                while (cursor.currentIndex < static_cast<int64_t>(cursor.keys.size())
                    && cursor.currentIndex > 0
                    && cursor.keys[cursor.currentIndex] == cursor.keys[cursor.currentIndex - 1])
                    ++cursor.currentIndex;

                if (cursor.currentIndex >= static_cast<int64_t>(cursor.keys.size())) {
                    cursor.done = true;
                    return false;
                }
            } else {
                while (cursor.currentIndex >= 0
                    && cursor.currentIndex + 1 < static_cast<int64_t>(cursor.keys.size())
                    && cursor.keys[cursor.currentIndex] == cursor.keys[cursor.currentIndex + 1])
                    --cursor.currentIndex;

                if (cursor.currentIndex < 0) {
                    cursor.done = true;
                    return false;
                }

                // Per IndexedDB spec, prevunique yields the lowest primary key
                // for each distinct index key: walk down to the start of the run.
                while (cursor.currentIndex > 0
                    && cursor.keys[cursor.currentIndex - 1] == cursor.keys[cursor.currentIndex])
                    --cursor.currentIndex;
            }
        }
        return true;
    };

    auto advanceOne = [&]() -> bool {
        for (uint64_t step = 0; step < advanceCount; ++step) {
            if (!stepOne())
                return false;
        }
        return true;
    };

    if (!advanceOne()) {
        outResult = IDBGetResult();
        return IDBError { };
    }

    // Key seeks step one record at a time (not advanceCount): the client
    // never supplies both a key and a count (continue(key)/continuePrimaryKey
    // pass count 0), and stepping by count here could jump past the target.
    // cmp is sign() of (current key vs target key), so forward seeks land on
    // the first key >= target and reverse seeks on the first key <= target.
    if (!data.keyData.isNull()) {
        while (!cursor.done) {
            auto cmp = cursor.keys[cursor.currentIndex] <=> data.keyData;
            if ((isForward && cmp >= 0) || (!isForward && cmp <= 0))
                break;

            if (!stepOne())
                break;
        }
    }

    if (data.primaryKeyData.isValid() && !cursor.done) {
        while (!cursor.done) {
            auto& currentKey = cursor.keys[cursor.currentIndex];
            if (currentKey != data.keyData)
                break;
            auto cmp = cursor.primaryKeys[cursor.currentIndex] <=> data.primaryKeyData;
            if ((isForward && cmp >= 0) || (!isForward && cmp <= 0))
                break;

            if (!stepOne())
                break;
        }
    }

    if (cursor.done) {
        outResult = IDBGetResult();
        return IDBError { };
    }

    if (cursor.info.cursorType() == IndexedDB::CursorType::KeyOnly) {
        outResult = IDBGetResult(cursor.keys[cursor.currentIndex], cursor.primaryKeys[cursor.currentIndex]);
    } else {
        auto& valBuffer = cursor.values[cursor.currentIndex];
        if (valBuffer.data()) {
            outResult = IDBGetResult(cursor.keys[cursor.currentIndex], cursor.primaryKeys[cursor.currentIndex], IDBValue(valBuffer), objectStoreInfo ? objectStoreInfo->keyPath() : std::nullopt);
        } else if (cursor.info.cursorSource() == IndexedDB::CursorSource::Index) {
            ThreadSafeDataBuffer valueBuffer;
            getObjectStoreValue(cursor.info.objectStoreIdentifier().toRawValue(), cursor.primaryKeys[cursor.currentIndex], valueBuffer);
            cursor.values[cursor.currentIndex] = valueBuffer;
            outResult = IDBGetResult(cursor.keys[cursor.currentIndex], cursor.primaryKeys[cursor.currentIndex], IDBValue(valueBuffer), objectStoreInfo ? objectStoreInfo->keyPath() : std::nullopt);
        } else {
            outResult = IDBGetResult(cursor.keys[cursor.currentIndex], cursor.primaryKeys[cursor.currentIndex], IDBValue(ThreadSafeDataBuffer()), objectStoreInfo ? objectStoreInfo->keyPath() : std::nullopt);
        }
    }

    return IDBError { };
}

IDBError Z_IDBStore::updateIndexRecordsWithIndexKey(const IDBResourceIdentifier& transactionIdentifier, const IDBIndexInfo& indexInfo, const IDBKeyData& key, const IndexKey& indexKey, std::optional<int64_t>)
{
    LOG(IndexedDB, "Z_IDBStore::updateIndexRecordsWithIndexKey");

    if (indexKey.isNull())
        return IDBError { };

    auto keys = extractIndexKeys(indexInfo, indexKey);

    // Unique-index backfill during createIndex over existing records:
    // validate all keys before writing so a violation leaves no partial entries.
    if (indexInfo.unique()) {
        for (auto& ik : keys) {
            Vector<std::tuple<IDBKeyData, IDBKeyData, ThreadSafeDataBuffer>> existing;
            auto err = scanIndexRecords(indexInfo.objectStoreIdentifier().toRawValue(), indexInfo.identifier().toRawValue(), IDBKeyRangeData(ik), existing);
            if (!err.isNull())
                return err;
            for (auto& rec : existing) {
                if (std::get<1>(rec) != key)
                    return IDBError { ConstraintError, "Unique index constraint violated"_s };
            }
        }
    }

    for (auto& ik : keys) {
        auto idxKeyBuf = serializeIDBKeyData(ik);
        if (!idxKeyBuf)
            continue;
        auto idxKeySpan = idxKeyBuf->span();

        auto pkBuffer = serializeIDBKeyData(key);
        if (!pkBuffer)
            continue;
        auto pkSpan = pkBuffer->span();

        // Same key layout as overwriteRecord: u32le indexKeyLen,
        // indexKeyBytes, primaryKeyBytes after (dbID, 0x05, osID, indexID).
        Vector<uint8_t> idxFullKey;
        writeU64(idxFullKey, m_databaseID);
        idxFullKey.append(0x05);
        writeU64(idxFullKey, indexInfo.objectStoreIdentifier().toRawValue());
        writeU64(idxFullKey, indexInfo.identifier().toRawValue());
        writeU32(idxFullKey, idxKeySpan.size());
        idxFullKey.append(idxKeySpan);
        idxFullKey.append(pkSpan);

        Vector<uint8_t> idxVal;
        writeU32(idxVal, pkSpan.size());
        idxVal.append(pkSpan);

        if (auto err = journaledPut(this, transactionIdentifier, idxFullKey.span(), idxVal.span()); !err.isNull())
            return err;
    }

    return IDBError { };
}

void Z_IDBStore::forEachObjectStoreRecord(const IDBResourceIdentifier&, IDBObjectStoreIdentifier objectStoreIdentifier, Function<void(RecordOrError&&)>&& apply)
{
    LOG(IndexedDB, "Z_IDBStore::forEachObjectStoreRecord");

    Vector<std::tuple<IDBKeyData, IDBKeyData, ThreadSafeDataBuffer>> records;
    auto error = scanObjectStoreRecords(objectStoreIdentifier.toRawValue(), IDBKeyRangeData::allKeys(), records);
    if (!error.isNull()) {
        apply(makeUnexpected(WTF::move(error)));
        return;
    }

    for (auto& record : records) {
        apply(ObjectStoreRecord { std::get<0>(record), IDBValue(std::get<2>(record)), std::nullopt });
    }
}

IDBObjectStoreInfo* Z_IDBStore::infoForObjectStore(IDBObjectStoreIdentifier objectStoreIdentifier)
{
    if (!m_databaseInfo)
        return nullptr;
    return m_databaseInfo->infoForExistingObjectStore(objectStoreIdentifier);
}

void Z_IDBStore::deleteBackingStore()
{
    LOG(IndexedDB, "Z_IDBStore::deleteBackingStore");
    // Delete only this database's keys (prefix = databaseID). The previous
    // implementation called Z_IDBStore_Clear(), wiping the entire
    // binarystore (Cache API, settings, other IDB databases).
    auto prefix = packU64(m_databaseID);
    uint8_t* scanPtr = nullptr;
    size_t scanLen = 0;
    if (Z_IDBStore_ScanPrefix_Dynamic(prefix.span().data(), prefix.size(), &scanPtr, &scanLen) == 0 && scanPtr) {
        Vector<Vector<uint8_t>> keys;
        const uint8_t* sdata = scanPtr;
        const uint8_t* send = scanPtr + scanLen;
        while (sdata + 4 <= send) {
            uint32_t klen = readU32(sdata, send);
            if (!klen || sdata + klen > send)
                break;
            Vector<uint8_t> key;
            key.append(std::span { sdata, static_cast<size_t>(klen) });
            keys.append(WTF::move(key));
            sdata += klen;
            if (sdata + 4 > send)
                break;
            uint32_t vlen = readU32(sdata, send);
            if (sdata + vlen > send)
                break;
            sdata += vlen;
        }
        Z_Free_Buffer(scanPtr, scanLen);
        for (auto& key : keys)
            checkIdbResult("Z_IDBStore_Delete(deleteDatabase)", Z_IDBStore_Delete(key.span().data(), key.size()));
    }
    auto registryKey = idbRegistryKey(m_identifier);
    checkIdbResult("Z_IDBStore_Delete(registry)", Z_IDBStore_Delete(registryKey.span().data(), registryKey.size()));
    checkIdbResult("Z_Storage_Flush(deleteDatabase)", Z_Storage_Flush());
    removeStoreJournals(this);
    m_pendingVersionChange.clear();
    m_writeTransactions.clear();
    m_cursors.clear();
    m_databaseInfo = nullptr;
    m_objectStoreInfoCache.clear();
}

void Z_IDBStore::close()
{
    LOG(IndexedDB, "Z_IDBStore::close");
    m_objectStoreInfoCache.clear();
}

} // namespace IDBServer
} // namespace WebCore
