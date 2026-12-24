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

struct Z_IDBObjectStoreMeta {
    uint64_t os_id;
    const uint8_t* name_ptr;
    size_t name_len;
    const uint8_t* key_path_ptr;
    size_t key_path_len;
    uint8_t auto_increment;
};

struct Z_IDBIndexMeta {
    uint64_t index_id;
    uint64_t os_id;
    const uint8_t* name_ptr;
    size_t name_len;
    const uint8_t* key_path_ptr;
    size_t key_path_len;
    uint8_t unique;
    uint8_t multi_entry;
};

struct Z_IDBScanEntry {
    const uint8_t* key_ptr;
    size_t key_len;
    const uint8_t* val_ptr;
    size_t val_len;
};

struct Z_IDBIndexKeyParts {
    uint64_t index_id;
    const uint8_t* index_key_ptr;
    size_t index_key_len;
    const uint8_t* primary_key_ptr;
    size_t primary_key_len;
};

extern "C" {
    int32_t Z_IDBStore_Put(const uint8_t* key, size_t key_len, const uint8_t* value, size_t value_len);
    int32_t Z_IDBStore_Get(const uint8_t* key, size_t key_len, uint8_t** out_ptr, size_t* out_len);
    int32_t Z_IDBStore_Delete(const uint8_t* key, size_t key_len);
    int32_t Z_IDBStore_ScanPrefix(const uint8_t* prefix, size_t prefix_len, uint8_t* out_buf, size_t out_buf_len);
    int32_t Z_IDBStore_ScanPrefix_Dynamic(const uint8_t* prefix, size_t prefix_len, uint8_t** out_ptr, size_t* out_len);
    int32_t Z_IDBStore_Clear();
    int32_t Z_Storage_Flush();
    void Z_Free_Buffer(uint8_t* ptr, size_t len);

    void Z_IDBCodec_FreeBuffer(uint8_t* ptr, size_t len);
    uint64_t Z_IDBCodec_HashIdentifier(const uint8_t* client_origin, size_t client_len, const uint8_t* top_origin, size_t top_len, const uint8_t* db_name, size_t db_len);
    int32_t Z_IDBCodec_BuildRegistryKey(const uint8_t* top_origin, size_t top_len, const uint8_t* client_origin, size_t client_len, const uint8_t* db_name, size_t db_len, uint8_t** out_ptr, size_t* out_len);
    size_t Z_IDBCodec_BuildPrefixKey(uint64_t db_id, uint8_t key_type, uint8_t* out_buf, size_t out_cap);
    size_t Z_IDBCodec_BuildOSPrefixKey(uint64_t db_id, uint8_t key_type, uint64_t os_id, uint8_t* out_buf, size_t out_cap);
    size_t Z_IDBCodec_BuildIndexPrefixKey(uint64_t db_id, uint8_t key_type, uint64_t os_id, uint64_t index_id, uint8_t* out_buf, size_t out_cap);
    int32_t Z_IDBCodec_BuildRecordKey(uint64_t db_id, uint64_t os_id, const uint8_t* key_ptr, size_t key_len, uint8_t** out_ptr, size_t* out_len);
    int32_t Z_IDBCodec_BuildIndexRecordKey(uint64_t db_id, uint64_t os_id, uint64_t index_id, const uint8_t* index_key_ptr, size_t index_key_len, const uint8_t* primary_key_ptr, size_t primary_key_len, uint8_t** out_ptr, size_t* out_len);
    size_t Z_IDBCodec_WriteU64LE(uint64_t val, uint8_t* out_buf, size_t out_cap);
    size_t Z_IDBCodec_WriteU32LE(uint32_t val, uint8_t* out_buf, size_t out_cap);
    uint64_t Z_IDBCodec_ReadU64LE(const uint8_t* buf, size_t buf_len, size_t* cursor);
    uint32_t Z_IDBCodec_ReadU32LE(const uint8_t* buf, size_t buf_len, size_t* cursor);
    size_t Z_IDBCodec_EncodeDatabaseMeta(uint64_t version, uint64_t max_index_id, uint64_t max_os_id, uint8_t* out_buf, size_t out_cap);
    int32_t Z_IDBCodec_DecodeDatabaseMeta(const uint8_t* buf, size_t buf_len, uint64_t* out_version, uint64_t* out_max_index_id, uint64_t* out_max_os_id);
    int32_t Z_IDBCodec_EncodeObjectStoreMeta(uint64_t os_id, const uint8_t* name_ptr, size_t name_len, const uint8_t* key_path_ptr, size_t key_path_len, uint8_t auto_increment, uint8_t** out_ptr, size_t* out_len);
    int32_t Z_IDBCodec_DecodeObjectStoreMeta(const uint8_t* buf, size_t buf_len, Z_IDBObjectStoreMeta* out_meta);
    int32_t Z_IDBCodec_EncodeIndexMeta(uint64_t index_id, uint64_t os_id, const uint8_t* name_ptr, size_t name_len, const uint8_t* key_path_ptr, size_t key_path_len, uint8_t unique, uint8_t multi_entry, uint8_t** out_ptr, size_t* out_len);
    int32_t Z_IDBCodec_DecodeIndexMeta(const uint8_t* buf, size_t buf_len, Z_IDBIndexMeta* out_meta);
    int32_t Z_IDBCodec_EncodeLenPrefixed(const uint8_t* data_ptr, size_t data_len, uint8_t** out_ptr, size_t* out_len);
    int32_t Z_IDBCodec_DecodeLenPrefixed(const uint8_t* buf, size_t buf_len, const uint8_t** out_data_ptr, size_t* out_data_len);
    int32_t Z_IDBCodec_NextScanEntry(const uint8_t* buf, size_t buf_len, size_t* cursor, uint8_t require_nonzero_val, Z_IDBScanEntry* out_entry);
    int32_t Z_IDBCodec_ParseIndexKeySuffix(const uint8_t* key, size_t key_len, size_t prefix_len, uint8_t has_index_id, Z_IDBIndexKeyParts* out_parts);
    int32_t Z_IDBCodec_NextGeneratorValue(uint64_t current, uint64_t* out_next);
    int32_t Z_IDBCodec_MaybeUpdateGeneratorValue(uint64_t current, double candidate, uint64_t* out_new);
}

namespace WebCore {
namespace IDBServer {

using enum WebCore::ExceptionCode;

WTF_MAKE_TZONE_ALLOCATED_IMPL(Z_IDBStore);

struct ZIdbCodecBuffer {
    uint8_t* ptr { nullptr };
    size_t len { 0 };
    ZIdbCodecBuffer() = default;
    ZIdbCodecBuffer(const ZIdbCodecBuffer&) = delete;
    ZIdbCodecBuffer& operator=(const ZIdbCodecBuffer&) = delete;
    ~ZIdbCodecBuffer() { if (ptr) Z_IDBCodec_FreeBuffer(ptr, len); }
    std::span<const uint8_t> span() const { return { ptr, len }; }
};

struct ZIdbStoreBuffer {
    uint8_t* ptr { nullptr };
    size_t len { 0 };
    ZIdbStoreBuffer() = default;
    ZIdbStoreBuffer(const ZIdbStoreBuffer&) = delete;
    ZIdbStoreBuffer& operator=(const ZIdbStoreBuffer&) = delete;
    ~ZIdbStoreBuffer() { if (ptr) Z_Free_Buffer(ptr, len); }
};

static uint64_t hashIdentifier(const IDBDatabaseIdentifier& identifier)
{
    auto client = identifier.origin().clientOrigin.databaseIdentifier().utf8();
    auto top = identifier.origin().topOrigin.databaseIdentifier().utf8();
    auto dbName = identifier.databaseName().utf8();
    return Z_IDBCodec_HashIdentifier(
        reinterpret_cast<const uint8_t*>(client.data()), client.length(),
        reinterpret_cast<const uint8_t*>(top.data()), top.length(),
        reinterpret_cast<const uint8_t*>(dbName.data()), dbName.length());
}

static Vector<uint8_t> idbRegistryKey(const IDBDatabaseIdentifier& identifier)
{
    auto top = identifier.origin().topOrigin.databaseIdentifier().utf8();
    auto client = identifier.origin().clientOrigin.databaseIdentifier().utf8();
    auto dbName = identifier.databaseName().utf8();
    ZIdbCodecBuffer buf;
    Vector<uint8_t> key;
    if (Z_IDBCodec_BuildRegistryKey(
        reinterpret_cast<const uint8_t*>(top.data()), top.length(),
        reinterpret_cast<const uint8_t*>(client.data()), client.length(),
        reinterpret_cast<const uint8_t*>(dbName.data()), dbName.length(),
        &buf.ptr, &buf.len) == 0 && buf.ptr && buf.len)
        key.append(buf.span());
    return key;
}

static Vector<uint8_t> encodeObjectStoreMetaValue(uint64_t osID, const String& name, const std::optional<IDBKeyPath>& keyPath, bool autoIncrement)
{
    auto keyPathBuffer = serializeIDBKeyPath(keyPath);
    auto nameUTF8 = name.utf8();
    std::span<const uint8_t> kpSpan;
    if (keyPathBuffer)
        kpSpan = keyPathBuffer->span();
    ZIdbCodecBuffer buf;
    Vector<uint8_t> val;
    if (Z_IDBCodec_EncodeObjectStoreMeta(
        osID,
        reinterpret_cast<const uint8_t*>(nameUTF8.data()), nameUTF8.length(),
        kpSpan.data(), kpSpan.size(),
        autoIncrement ? 1 : 0,
        &buf.ptr, &buf.len) == 0 && buf.ptr && buf.len)
        val.append(buf.span());
    return val;
}

static Vector<uint8_t> encodeIndexMetaValue(const IDBIndexInfo& idxInfo, const String& name)
{
    auto keyPathBuffer = serializeIDBKeyPath(idxInfo.keyPath());
    auto nameUTF8 = name.utf8();
    std::span<const uint8_t> kpSpan;
    if (keyPathBuffer)
        kpSpan = keyPathBuffer->span();
    ZIdbCodecBuffer buf;
    Vector<uint8_t> val;
    if (Z_IDBCodec_EncodeIndexMeta(
        idxInfo.identifier().toRawValue(),
        idxInfo.objectStoreIdentifier().toRawValue(),
        reinterpret_cast<const uint8_t*>(nameUTF8.data()), nameUTF8.length(),
        kpSpan.data(), kpSpan.size(),
        idxInfo.unique() ? 1 : 0,
        idxInfo.multiEntry() ? 1 : 0,
        &buf.ptr, &buf.len) == 0 && buf.ptr && buf.len)
        val.append(buf.span());
    return val;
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

    ZIdbStoreBuffer outBuf;
    if (Z_IDBStore_Get(keySpan.data(), keySpan.size(), &outBuf.ptr, &outBuf.len) == 0) {
        Vector<uint8_t> priorValue;
        if (outBuf.ptr && outBuf.len)
            priorValue.append(std::span<const uint8_t> { outBuf.ptr, outBuf.len });
        entry.priorValue = WTF::move(priorValue);
    }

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

static IDBError deleteEntriesWithPrefix(const Z_IDBStore* store, const IDBResourceIdentifier& transactionIdentifier, const Vector<uint8_t>& prefix, const String& scanErrorMessage)
{
    ZIdbStoreBuffer scanBuf;
    if (Z_IDBStore_ScanPrefix_Dynamic(prefix.span().data(), prefix.size(), &scanBuf.ptr, &scanBuf.len) != 0)
        return IDBError { UnknownError, scanErrorMessage };
    if (!scanBuf.ptr || !scanBuf.len)
        return IDBError { };
    size_t cursor = 0;
    Z_IDBScanEntry entry { };
    while (Z_IDBCodec_NextScanEntry(scanBuf.ptr, scanBuf.len, &cursor, 0, &entry)) {
        if (auto err = journaledDelete(store, transactionIdentifier, std::span<const uint8_t> { entry.key_ptr, entry.key_len }); !err.isNull())
            return err;
    }
    return IDBError { };
}

static IDBError putIndexRecord(const Z_IDBStore* store, const IDBResourceIdentifier& transactionIdentifier, uint64_t dbID, uint64_t osID, uint64_t indexID, const IDBKeyData& indexKey, const IDBKeyData& primaryKey)
{
    auto idxKeyBuf = serializeIDBKeyData(indexKey);
    if (!idxKeyBuf)
        return IDBError { };
    auto pkBuffer = serializeIDBKeyData(primaryKey);
    if (!pkBuffer)
        return IDBError { };

    auto idxKeySpan = idxKeyBuf->span();
    auto pkSpan = pkBuffer->span();
    ZIdbCodecBuffer idxFullKey;
    if (Z_IDBCodec_BuildIndexRecordKey(dbID, osID, indexID, idxKeySpan.data(), idxKeySpan.size(), pkSpan.data(), pkSpan.size(), &idxFullKey.ptr, &idxFullKey.len) != 0)
        return IDBError { UnknownError, "Failed to encode IndexedDB index key"_s };

    ZIdbCodecBuffer idxVal;
    if (Z_IDBCodec_EncodeLenPrefixed(pkSpan.data(), pkSpan.size(), &idxVal.ptr, &idxVal.len) != 0)
        return IDBError { UnknownError, "Failed to encode IndexedDB index value"_s };

    return journaledPut(store, transactionIdentifier, idxFullKey.span(), idxVal.span());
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
    uint8_t tmp[8];
    Z_IDBCodec_WriteU64LE(val, tmp, sizeof(tmp));
    buf.append(std::span<const uint8_t> { tmp, sizeof(tmp) });
}

void Z_IDBStore::writeU32(Vector<uint8_t>& buf, uint32_t val)
{
    uint8_t tmp[4];
    Z_IDBCodec_WriteU32LE(val, tmp, sizeof(tmp));
    buf.append(std::span<const uint8_t> { tmp, sizeof(tmp) });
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
    size_t cur = 0;
    size_t len = (end > data) ? static_cast<size_t>(end - data) : 0;
    uint64_t val = Z_IDBCodec_ReadU64LE(data, len, &cur);
    data += cur;
    return val;
}

uint32_t Z_IDBStore::readU32(const uint8_t*& data, const uint8_t* end)
{
    size_t cur = 0;
    size_t len = (end > data) ? static_cast<size_t>(end - data) : 0;
    uint32_t val = Z_IDBCodec_ReadU32LE(data, len, &cur);
    data += cur;
    return val;
}

Vector<uint8_t> Z_IDBStore::makeKey(uint8_t type) const
{
    uint8_t tmp[9];
    size_t n = Z_IDBCodec_BuildPrefixKey(m_databaseID, type, tmp, sizeof(tmp));
    Vector<uint8_t> key;
    key.append(std::span<const uint8_t> { tmp, n });
    return key;
}

Vector<uint8_t> Z_IDBStore::makeKeyWithOS(uint8_t type, uint64_t osID) const
{
    uint8_t tmp[17];
    size_t n = Z_IDBCodec_BuildOSPrefixKey(m_databaseID, type, osID, tmp, sizeof(tmp));
    Vector<uint8_t> key;
    key.append(std::span<const uint8_t> { tmp, n });
    return key;
}

Vector<uint8_t> Z_IDBStore::makeKeyWithOSAndIndex(uint8_t type, uint64_t osID, uint64_t indexID) const
{
    uint8_t tmp[25];
    size_t n = Z_IDBCodec_BuildIndexPrefixKey(m_databaseID, type, osID, indexID, tmp, sizeof(tmp));
    Vector<uint8_t> key;
    key.append(std::span<const uint8_t> { tmp, n });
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
    ZIdbStoreBuffer outBuf;
    if (Z_IDBStore_Get(metaKey.span().data(), metaKey.size(), &outBuf.ptr, &outBuf.len) == 0 && outBuf.ptr && outBuf.len > 0) {
        uint64_t version = 0;
        uint64_t maxIndexID = 0;
        uint64_t maxObjectStoreID = 0;
        checkIdbResult("Z_IDBCodec_DecodeDatabaseMeta", Z_IDBCodec_DecodeDatabaseMeta(outBuf.ptr, outBuf.len, &version, &maxIndexID, &maxObjectStoreID));
        m_maxIndexID = maxIndexID;
        m_maxObjectStoreID = maxObjectStoreID;
        m_databaseInfo = makeUnique<IDBDatabaseInfo>(m_identifier.databaseName(), version, maxIndexID);
    } else {
        m_databaseInfo = makeUnique<IDBDatabaseInfo>(m_identifier.databaseName(), 0, 0);
        uint8_t val[24];
        size_t valLen = Z_IDBCodec_EncodeDatabaseMeta(0ULL, 0ULL, 0ULL, val, sizeof(val));
        checkIdbResult("Z_IDBStore_Put(meta-init)", Z_IDBStore_Put(metaKey.span().data(), metaKey.size(), val, valLen));
    }

    auto osPrefix = makeKey(0x02);
    ZIdbStoreBuffer osScanBuf;
    int32_t osScanRc = Z_IDBStore_ScanPrefix_Dynamic(osPrefix.span().data(), osPrefix.size(), &osScanBuf.ptr, &osScanBuf.len);
    if (osScanRc != 0) {
        checkIdbResult("Z_IDBStore_ScanPrefix_Dynamic(objectStores)", osScanRc);
    } else if (osScanBuf.ptr) {
        size_t cursor = 0;
        Z_IDBScanEntry entry { };
        while (Z_IDBCodec_NextScanEntry(osScanBuf.ptr, osScanBuf.len, &cursor, 1, &entry)) {
            Z_IDBObjectStoreMeta meta { };
            int32_t decodeRc = Z_IDBCodec_DecodeObjectStoreMeta(entry.val_ptr, entry.val_len, &meta);
            if (decodeRc != 0) {
                checkIdbResult("Z_IDBCodec_DecodeObjectStoreMeta", decodeRc);
                continue;
            }
            String osName;
            if (meta.name_ptr && meta.name_len)
                osName = String::fromUTF8(std::span { reinterpret_cast<const char*>(meta.name_ptr), meta.name_len });
            std::optional<IDBKeyPath> keyPath;
            if (meta.key_path_ptr && meta.key_path_len)
                deserializeIDBKeyPath(std::span { meta.key_path_ptr, meta.key_path_len }, keyPath);

            IDBObjectStoreInfo osInfo(IDBObjectStoreIdentifier(meta.os_id), osName, WTF::move(keyPath), meta.auto_increment != 0);
            m_databaseInfo->addExistingObjectStore(osInfo);
            m_objectStoreInfoCache.set(IDBObjectStoreIdentifier(meta.os_id), WTF::move(osInfo));
            m_maxObjectStoreID = std::max(m_maxObjectStoreID, meta.os_id);
        }
    }

    // Reload index metadata (0x04) written by addIndex(); without this,
    // indexes vanish on reopen while their records remain.
    auto idxPrefix = makeKey(0x04);
    ZIdbStoreBuffer idxScanBuf;
    int32_t idxScanRc = Z_IDBStore_ScanPrefix_Dynamic(idxPrefix.span().data(), idxPrefix.size(), &idxScanBuf.ptr, &idxScanBuf.len);
    if (idxScanRc != 0) {
        checkIdbResult("Z_IDBStore_ScanPrefix_Dynamic(indexes)", idxScanRc);
    } else if (idxScanBuf.ptr) {
        size_t cursor = 0;
        Z_IDBScanEntry entry { };
        while (Z_IDBCodec_NextScanEntry(idxScanBuf.ptr, idxScanBuf.len, &cursor, 1, &entry)) {
            Z_IDBIndexMeta meta { };
            int32_t decodeRc = Z_IDBCodec_DecodeIndexMeta(entry.val_ptr, entry.val_len, &meta);
            if (decodeRc != 0) {
                checkIdbResult("Z_IDBCodec_DecodeIndexMeta", decodeRc);
                continue;
            }
            String idxName;
            if (meta.name_ptr && meta.name_len)
                idxName = String::fromUTF8(std::span { reinterpret_cast<const char*>(meta.name_ptr), meta.name_len });
            std::optional<IDBKeyPath> keyPath;
            if (meta.key_path_ptr && meta.key_path_len)
                deserializeIDBKeyPath(std::span { meta.key_path_ptr, meta.key_path_len }, keyPath);

            if (auto* osInfo = m_databaseInfo->infoForExistingObjectStore(IDBObjectStoreIdentifier(meta.os_id))) {
                IDBIndexInfo idxInfo(IDBIndexIdentifier(meta.index_id), IDBObjectStoreIdentifier(meta.os_id), idxName, keyPath ? WTF::move(*keyPath) : IDBKeyPath(), meta.unique != 0, meta.multi_entry != 0);
                osInfo->addExistingIndex(idxInfo);
                m_maxIndexID = std::max(m_maxIndexID, meta.index_id);
                m_databaseInfo->setMaxIndexID(m_maxIndexID);
            }
        }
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
    uint8_t val[24];
    size_t valLen = Z_IDBCodec_EncodeDatabaseMeta(m_databaseInfo->version(), m_maxIndexID, m_maxObjectStoreID, val, sizeof(val));
    checkIdbResult("Z_IDBStore_Put(meta-save)", Z_IDBStore_Put(metaKey.span().data(), metaKey.size(), val, valLen));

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
            if (auto reloadErr = getOrEstablishDatabaseInfo(reloadedInfo); !reloadErr.isNull())
                fprintf(stderr, "[ZAWRA-IDB] abortTransaction: getOrEstablishDatabaseInfo reload failed: %s\n", reloadErr.message().utf8().data());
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

    auto val = encodeObjectStoreMetaValue(info.identifier().toRawValue(), info.name(), info.keyPath(), info.autoIncrement());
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
    if (auto err = journaledDelete(this, transactionIdentifier, makeKeyWithOS(0x02, rawOSID).span()); !err.isNull())
        return err;
    if (auto err = journaledDelete(this, transactionIdentifier, makeKeyWithOS(0x07, rawOSID).span()); !err.isNull())
        return err;
    if (auto err = deleteEntriesWithPrefix(this, transactionIdentifier, makeKeyWithOS(0x03, rawOSID), "Failed to scan object store entries for deletion"_s); !err.isNull())
        return err;
    if (auto err = deleteEntriesWithPrefix(this, transactionIdentifier, makeKeyWithOS(0x04, rawOSID), "Failed to scan object store entries for deletion"_s); !err.isNull())
        return err;
    if (auto err = deleteEntriesWithPrefix(this, transactionIdentifier, makeKeyWithOS(0x05, rawOSID), "Failed to scan object store entries for deletion"_s); !err.isNull())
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

    auto val = encodeObjectStoreMetaValue(updatedInfo->identifier().toRawValue(), newName, updatedInfo->keyPath(), updatedInfo->autoIncrement());
    if (auto err = journaledPut(this, transactionIdentifier, metaKey.span(), val.span()); !err.isNull())
        return err;

    auto it = m_objectStoreInfoCache.find(objectStoreIdentifier);
    if (it != m_objectStoreInfoCache.end())
        it->value.rename(newName);

    return IDBError { };
}

IDBError Z_IDBStore::clearObjectStore(const IDBResourceIdentifier& transactionIdentifier, IDBObjectStoreIdentifier objectStoreIdentifier)
{
    LOG(IndexedDB, "Z_IDBStore::clearObjectStore - %" PRIu64, objectStoreIdentifier.toRawValue());

    if (auto err = deleteEntriesWithPrefix(this, transactionIdentifier, makeKeyWithOS(0x03, objectStoreIdentifier.toRawValue()), "Failed to scan entries while clearing object store"_s); !err.isNull())
        return err;
    if (auto err = deleteEntriesWithPrefix(this, transactionIdentifier, makeKeyWithOS(0x05, objectStoreIdentifier.toRawValue()), "Failed to scan entries while clearing object store"_s); !err.isNull())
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

    auto val = encodeIndexMetaValue(info, info.name());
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
    if (auto err = deleteIndex(transactionIdentifier, objectStoreIdentifier, indexIdentifier); !err.isNull())
        fprintf(stderr, "[ZAWRA-IDB] revertAddIndex: deleteIndex failed: %s\n", err.message().utf8().data());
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

    if (auto err = journaledDelete(this, transactionIdentifier, makeKeyWithOSAndIndex(0x04, rawOSID, rawIdxID).span()); !err.isNull())
        return err;
    if (auto err = deleteEntriesWithPrefix(this, transactionIdentifier, makeKeyWithOSAndIndex(0x05, rawOSID, rawIdxID), "Failed to scan index records for deletion"_s); !err.isNull())
        return err;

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

    auto val = encodeIndexMetaValue(*idxInfo, newName);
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
    ZIdbCodecBuffer fullKey;
    if (Z_IDBCodec_BuildRecordKey(m_databaseID, objectStoreIdentifier.toRawValue(), span.data(), span.size(), &fullKey.ptr, &fullKey.len) != 0)
        return IDBError { UnknownError, "Unable to encode key"_s };

    ZIdbStoreBuffer outBuf;
    keyExists = (Z_IDBStore_Get(fullKey.ptr, fullKey.len, &outBuf.ptr, &outBuf.len) == 0 && outBuf.ptr && outBuf.len > 0);
    return IDBError { };
}

IDBError Z_IDBStore::deleteIndexEntriesForPrimaryKeyRange(const IDBResourceIdentifier& transactionIdentifier, uint64_t objectStoreIdentifier, const IDBKeyRangeData& primaryKeyRange)
{
    auto idxOSPrefix = makeKeyWithOS(0x05, objectStoreIdentifier);
    ZIdbStoreBuffer scanBuf;
    if (Z_IDBStore_ScanPrefix_Dynamic(idxOSPrefix.span().data(), idxOSPrefix.size(), &scanBuf.ptr, &scanBuf.len) != 0)
        return IDBError { UnknownError, "Failed to scan index records for cleanup"_s };
    if (!scanBuf.ptr || !scanBuf.len)
        return IDBError { };

    size_t cursor = 0;
    Z_IDBScanEntry entry { };
    while (Z_IDBCodec_NextScanEntry(scanBuf.ptr, scanBuf.len, &cursor, 0, &entry)) {
        Z_IDBIndexKeyParts parts { };
        if (!Z_IDBCodec_ParseIndexKeySuffix(entry.key_ptr, entry.key_len, idxOSPrefix.size(), 1, &parts))
            continue;

        IDBKeyData primaryKey;
        if (!deserializeIDBKeyData(std::span { parts.primary_key_ptr, parts.primary_key_len }, primaryKey))
            continue;

        if (keyMatchesRange(primaryKey, primaryKeyRange)) {
            if (auto err = journaledDelete(this, transactionIdentifier, std::span<const uint8_t> { entry.key_ptr, entry.key_len }); !err.isNull())
                return err;
        }
    }
    return IDBError { };
}

IDBError Z_IDBStore::deleteRange(const IDBResourceIdentifier& transactionIdentifier, IDBObjectStoreIdentifier objectStoreIdentifier, const IDBKeyRangeData& range)
{
    LOG(IndexedDB, "Z_IDBStore::deleteRange");

    auto recPrefix = makeKeyWithOS(0x03, objectStoreIdentifier.toRawValue());
    ZIdbStoreBuffer scanBuf;
    if (Z_IDBStore_ScanPrefix_Dynamic(recPrefix.span().data(), recPrefix.size(), &scanBuf.ptr, &scanBuf.len) != 0)
        return IDBError { UnknownError, "Failed to scan object store records for deletion"_s };
    if (!scanBuf.ptr || !scanBuf.len)
        return deleteIndexEntriesForPrimaryKeyRange(transactionIdentifier, objectStoreIdentifier.toRawValue(), range);

    size_t cursor = 0;
    Z_IDBScanEntry entry { };
    while (Z_IDBCodec_NextScanEntry(scanBuf.ptr, scanBuf.len, &cursor, 0, &entry)) {
        size_t keyDataOffset = recPrefix.size();
        if (entry.key_len <= keyDataOffset)
            continue;
        IDBKeyData storedKey;
        if (deserializeIDBKeyData(std::span { entry.key_ptr + keyDataOffset, entry.key_len - keyDataOffset }, storedKey) && keyMatchesRange(storedKey, range)) {
            if (auto err = journaledDelete(this, transactionIdentifier, std::span<const uint8_t> { entry.key_ptr, entry.key_len }); !err.isNull())
                return err;
        }
    }

    return deleteIndexEntriesForPrimaryKeyRange(transactionIdentifier, objectStoreIdentifier.toRawValue(), range);
}

IDBError Z_IDBStore::overwriteRecord(const IDBResourceIdentifier& transactionIdentifier, const IDBObjectStoreInfo& objectStoreInfo, const IDBKeyData& keyData, const IndexIDToIndexKeyMap& indexKeys, const IDBValue& value)
{
    LOG(IndexedDB, "Z_IDBStore::overwriteRecord");

    auto keyBuffer = serializeIDBKeyData(keyData);
    if (!keyBuffer)
        return IDBError { UnknownError, "Unable to serialize key"_s };

    auto keySpan = keyBuffer->span();
    ZIdbCodecBuffer fullKey;
    if (Z_IDBCodec_BuildRecordKey(m_databaseID, objectStoreInfo.identifier().toRawValue(), keySpan.data(), keySpan.size(), &fullKey.ptr, &fullKey.len) != 0)
        return IDBError { UnknownError, "Unable to encode key"_s };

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

    const auto* dataPtr = value.data().data();
    std::span<const uint8_t> payloadSpan;
    if (dataPtr)
        payloadSpan = dataPtr->span();
    ZIdbCodecBuffer val;
    if (Z_IDBCodec_EncodeLenPrefixed(payloadSpan.data(), payloadSpan.size(), &val.ptr, &val.len) != 0)
        return IDBError { UnknownError, "Unable to encode record value"_s };

    if (auto err = journaledPut(this, transactionIdentifier, fullKey.span(), val.span()); !err.isNull())
        return err;

    for (auto& entry : indexKeys) {
        auto indexIt = objectStoreInfo.indexMap().find(entry.key);
        if (indexIt == objectStoreInfo.indexMap().end())
            continue;

        uint64_t indexID = entry.key.toRawValue();
        auto keys = extractIndexKeys(indexIt->value, entry.value);

        for (auto& ik : keys) {
            if (auto err = putIndexRecord(this, transactionIdentifier, m_databaseID, objectStoreInfo.identifier().toRawValue(), indexID, ik, keyData); !err.isNull())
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
            if (auto valErr = getObjectStoreValue(data.objectStoreIdentifier.toRawValue(), primaryKey, valueBuffer); !valErr.isNull())
                fprintf(stderr, "[ZAWRA-IDB] getAllRecordsForIndex: getObjectStoreValue failed: %s\n", valErr.message().utf8().data());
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
    if (auto valErr = getObjectStoreValue(objectStoreIdentifier.toRawValue(), primaryKey, valueBuffer); !valErr.isNull())
        fprintf(stderr, "[ZAWRA-IDB] getIndexRecord: getObjectStoreValue failed: %s\n", valErr.message().utf8().data());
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

    ZIdbStoreBuffer outBuf;
    uint64_t currentValue = 0;
    if (Z_IDBStore_Get(genKey.span().data(), genKey.size(), &outBuf.ptr, &outBuf.len) == 0 && outBuf.ptr && outBuf.len >= 8) {
        size_t cur = 0;
        currentValue = Z_IDBCodec_ReadU64LE(outBuf.ptr, outBuf.len, &cur);
    }

    if (Z_IDBCodec_NextGeneratorValue(currentValue, &keyNumber) != 0)
        return IDBError { ConstraintError, "Cannot generate new key value over 2^53 for object store operation"_s };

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

    ZIdbStoreBuffer outBuf;
    uint64_t currentValue = 0;
    if (Z_IDBStore_Get(genKey.span().data(), genKey.size(), &outBuf.ptr, &outBuf.len) == 0 && outBuf.ptr && outBuf.len >= 8) {
        size_t cur = 0;
        currentValue = Z_IDBCodec_ReadU64LE(outBuf.ptr, outBuf.len, &cur);
    }

    uint64_t newVal = 0;
    if (!Z_IDBCodec_MaybeUpdateGeneratorValue(currentValue, newKeyNumber, &newVal))
        return IDBError { };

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
    ZIdbCodecBuffer recFullKey;
    if (Z_IDBCodec_BuildRecordKey(m_databaseID, objectStoreIdentifier, pkSpan.data(), pkSpan.size(), &recFullKey.ptr, &recFullKey.len) != 0)
        return IDBError { UnknownError };

    ZIdbStoreBuffer recOut;
    if (Z_IDBStore_Get(recFullKey.ptr, recFullKey.len, &recOut.ptr, &recOut.len) == 0 && recOut.ptr && recOut.len > 0) {
        const uint8_t* payloadPtr = nullptr;
        size_t payloadLen = 0;
        if (Z_IDBCodec_DecodeLenPrefixed(recOut.ptr, recOut.len, &payloadPtr, &payloadLen) && payloadPtr && payloadLen)
            outBuffer = ThreadSafeDataBuffer::copyData(std::span { payloadPtr, payloadLen });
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
    ZIdbStoreBuffer scanBuf;
    auto recPrefix = makeKeyWithOS(0x03, objectStoreIdentifier);
    int32_t rc = Z_IDBStore_ScanPrefix_Dynamic(recPrefix.span().data(), recPrefix.size(), &scanBuf.ptr, &scanBuf.len);
    if (rc != 0) {
        checkIdbResult("Z_IDBStore_ScanPrefix_Dynamic(objectStoreRecords)", rc);
        return IDBError { UnknownError, "Failed to scan object store records"_s };
    }
    if (!scanBuf.ptr || !scanBuf.len)
        return IDBError { };

    size_t cursor = 0;
    Z_IDBScanEntry entry { };
    while (Z_IDBCodec_NextScanEntry(scanBuf.ptr, scanBuf.len, &cursor, 0, &entry)) {
        size_t keyDataOffset = recPrefix.size();
        if (entry.key_len <= keyDataOffset)
            continue;

        IDBKeyData storedKey;
        if (!deserializeIDBKeyData(std::span { entry.key_ptr + keyDataOffset, entry.key_len - keyDataOffset }, storedKey))
            continue;
        if (!keyMatchesRange(storedKey, range))
            continue;

        const uint8_t* payloadPtr = nullptr;
        size_t payloadLen = 0;
        ThreadSafeDataBuffer valueBuffer;
        if (Z_IDBCodec_DecodeLenPrefixed(entry.val_ptr, entry.val_len, &payloadPtr, &payloadLen) && payloadPtr && payloadLen)
            valueBuffer = ThreadSafeDataBuffer::copyData(std::span { payloadPtr, payloadLen });

        outRecords.append({ IDBKeyData(storedKey), IDBKeyData(storedKey), valueBuffer });
    }

    std::sort(outRecords.begin(), outRecords.end(), [](const auto& a, const auto& b) { return std::get<0>(a) < std::get<0>(b); });
    return IDBError { };
}

IDBError Z_IDBStore::scanIndexRecords(uint64_t objectStoreIdentifier, uint64_t indexIdentifier, const IDBKeyRangeData& range, Vector<std::tuple<IDBKeyData, IDBKeyData, ThreadSafeDataBuffer>>& outRecords)
{
    ZIdbStoreBuffer scanBuf;
    auto idxRecPrefix = makeKeyWithOSAndIndex(0x05, objectStoreIdentifier, indexIdentifier);
    if (Z_IDBStore_ScanPrefix_Dynamic(idxRecPrefix.span().data(), idxRecPrefix.size(), &scanBuf.ptr, &scanBuf.len) != 0)
        return IDBError { UnknownError, "Failed to scan index records"_s };
    if (!scanBuf.ptr || !scanBuf.len)
        return IDBError { };

    size_t cursor = 0;
    Z_IDBScanEntry entry { };
    while (Z_IDBCodec_NextScanEntry(scanBuf.ptr, scanBuf.len, &cursor, 0, &entry)) {
        Z_IDBIndexKeyParts parts { };
        if (!Z_IDBCodec_ParseIndexKeySuffix(entry.key_ptr, entry.key_len, idxRecPrefix.size(), 0, &parts))
            continue;

        IDBKeyData indexKey;
        if (!deserializeIDBKeyData(std::span { parts.index_key_ptr, parts.index_key_len }, indexKey))
            continue;
        if (!keyMatchesRange(indexKey, range))
            continue;

        IDBKeyData primaryKey;
        if (!deserializeIDBKeyData(std::span { parts.primary_key_ptr, parts.primary_key_len }, primaryKey))
            continue;

        outRecords.append({ WTF::move(indexKey), WTF::move(primaryKey), ThreadSafeDataBuffer() });
    }

    std::sort(outRecords.begin(), outRecords.end(), [](const auto& a, const auto& b) {
        if (std::get<0>(a) != std::get<0>(b))
            return std::get<0>(a) < std::get<0>(b);
        return std::get<1>(a) < std::get<1>(b);
    });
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
            if (auto valErr = getObjectStoreValue(info.objectStoreIdentifier().toRawValue(), cursorState->primaryKeys[cursorState->currentIndex], valueBuffer); !valErr.isNull())
                fprintf(stderr, "[ZAWRA-IDB] openCursor: getObjectStoreValue failed: %s\n", valErr.message().utf8().data());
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
            if (auto valErr = getObjectStoreValue(cursor.info.objectStoreIdentifier().toRawValue(), cursor.primaryKeys[cursor.currentIndex], valueBuffer); !valErr.isNull())
                fprintf(stderr, "[ZAWRA-IDB] iterateCursor: getObjectStoreValue failed: %s\n", valErr.message().utf8().data());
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
        if (auto err = putIndexRecord(this, transactionIdentifier, m_databaseID, indexInfo.objectStoreIdentifier().toRawValue(), indexInfo.identifier().toRawValue(), ik, key); !err.isNull())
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
    ZIdbStoreBuffer scanBuf;
    if (Z_IDBStore_ScanPrefix_Dynamic(prefix.span().data(), prefix.size(), &scanBuf.ptr, &scanBuf.len) == 0 && scanBuf.ptr) {
        Vector<Vector<uint8_t>> keys;
        size_t cursor = 0;
        Z_IDBScanEntry entry { };
        while (Z_IDBCodec_NextScanEntry(scanBuf.ptr, scanBuf.len, &cursor, 0, &entry)) {
            Vector<uint8_t> key;
            key.append(std::span { entry.key_ptr, entry.key_len });
            keys.append(WTF::move(key));
        }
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
