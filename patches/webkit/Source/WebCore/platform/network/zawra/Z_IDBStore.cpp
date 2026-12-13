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
#include <tuple>
#include <wtf/text/StringBuilder.h>
#include <wtf/TZoneMallocInlines.h>
#include <wtf/StdLibExtras.h>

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

Z_IDBStore::~Z_IDBStore() = default;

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
        Z_IDBStore_Put(metaKey.span().data(), metaKey.size(), val.span().data(), val.size());
    }

    auto osPrefix = makeKey(0x02);
    uint8_t scanBuf[65536] { };
    int32_t scanResult = Z_IDBStore_ScanPrefix(osPrefix.span().data(), osPrefix.size(), scanBuf, sizeof(scanBuf));
    if (scanResult == 0) {
        const uint8_t* sdata = scanBuf;
        const uint8_t* send = scanBuf + sizeof(scanBuf);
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
    Z_IDBStore_Put(metaKey.span().data(), metaKey.size(), val.span().data(), val.size());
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
    m_pendingVersionChange.remove(transactionIdentifier);
    m_writeTransactions.remove(transactionIdentifier);
    return IDBError { };
}

IDBError Z_IDBStore::commitTransaction(const IDBResourceIdentifier& transactionIdentifier)
{
    LOG(IndexedDB, "Z_IDBStore::commitTransaction");
    // Persist the new version on versionchange commit; UniqueIDBDatabase
    // only updates its own copy, so without this every reopen re-runs upgrade.
    uint64_t pendingVersion = m_pendingVersionChange.take(transactionIdentifier);
    if (pendingVersion && m_databaseInfo) {
        m_databaseInfo->setVersion(pendingVersion);
        persistDatabaseMeta();
    }
    bool wasWriteTransaction = m_writeTransactions.take(transactionIdentifier);
    if (wasWriteTransaction || pendingVersion) {
        // Durability: the NetworkProcess never flushes on exit (the
        // UIProcess flush truncates the shared WAL), so write SSTs now,
        // while this process is alive, before acknowledging the commit.
        Z_Storage_Flush();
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
    Z_IDBStore_Put(key.span().data(), key.size(), val.span().data(), val.size());

    auto genKey = makeKeyWithOS(0x07, info.identifier().toRawValue());
    auto genVal = packU64(0ULL);
    Z_IDBStore_Put(genKey.span().data(), genKey.size(), genVal.span().data(), genVal.size());

    m_databaseInfo->addExistingObjectStore(info);
    m_objectStoreInfoCache.set(info.identifier(), info);
    m_maxObjectStoreID = std::max(m_maxObjectStoreID, info.identifier().toRawValue());

    return IDBError { };
}

IDBError Z_IDBStore::deleteObjectStore(const IDBResourceIdentifier&, IDBObjectStoreIdentifier objectStoreIdentifier)
{
    LOG(IndexedDB, "Z_IDBStore::deleteObjectStore - %" PRIu64, objectStoreIdentifier.toRawValue());

    ASSERT(m_databaseInfo);
    auto* osInfo = m_databaseInfo->infoForExistingObjectStore(objectStoreIdentifier);
    if (!osInfo)
        return IDBError { ConstraintError };

    uint64_t rawOSID = objectStoreIdentifier.toRawValue();
    auto metaKey = makeKeyWithOS(0x02, rawOSID);
    Z_IDBStore_Delete(metaKey.span().data(), metaKey.size());

    auto genKey = makeKeyWithOS(0x07, rawOSID);
    Z_IDBStore_Delete(genKey.span().data(), genKey.size());

    uint8_t scanBuf[65536] { };
    auto recPrefix = makeKeyWithOS(0x03, rawOSID);
    if (Z_IDBStore_ScanPrefix(recPrefix.span().data(), recPrefix.size(), scanBuf, sizeof(scanBuf)) == 0) {
        const uint8_t* sdata = scanBuf;
        const uint8_t* send = scanBuf + sizeof(scanBuf);
        while (sdata + 4 <= send) {
            uint32_t klen = readU32(sdata, send);
            if (!klen || sdata + klen > send)
                break;
            Z_IDBStore_Delete(sdata, klen);
            sdata += klen;
            if (sdata + 4 > send)
                break;
            uint32_t vlen = readU32(sdata, send);
            sdata += vlen;
        }
    }

    auto idxPrefix = makeKeyWithOS(0x04, rawOSID);
    if (Z_IDBStore_ScanPrefix(idxPrefix.span().data(), idxPrefix.size(), scanBuf, sizeof(scanBuf)) == 0) {
        const uint8_t* sdata = scanBuf;
        const uint8_t* send = scanBuf + sizeof(scanBuf);
        while (sdata + 4 <= send) {
            uint32_t klen = readU32(sdata, send);
            if (!klen || sdata + klen > send)
                break;
            Z_IDBStore_Delete(sdata, klen);
            sdata += klen;
            if (sdata + 4 > send)
                break;
            uint32_t vlen = readU32(sdata, send);
            sdata += vlen;
        }
    }

    auto idxRecPrefix = makeKeyWithOS(0x05, rawOSID);
    if (Z_IDBStore_ScanPrefix(idxRecPrefix.span().data(), idxRecPrefix.size(), scanBuf, sizeof(scanBuf)) == 0) {
        const uint8_t* sdata = scanBuf;
        const uint8_t* send = scanBuf + sizeof(scanBuf);
        while (sdata + 4 <= send) {
            uint32_t klen = readU32(sdata, send);
            if (!klen || sdata + klen > send)
                break;
            Z_IDBStore_Delete(sdata, klen);
            sdata += klen;
            if (sdata + 4 > send)
                break;
            uint32_t vlen = readU32(sdata, send);
            sdata += vlen;
        }
    }

    m_databaseInfo->deleteObjectStore(objectStoreIdentifier);
    m_objectStoreInfoCache.remove(objectStoreIdentifier);

    return IDBError { };
}

IDBError Z_IDBStore::renameObjectStore(const IDBResourceIdentifier&, IDBObjectStoreIdentifier objectStoreIdentifier, const String& newName)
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

    Z_IDBStore_Put(metaKey.span().data(), metaKey.size(), val.span().data(), val.size());

    auto it = m_objectStoreInfoCache.find(objectStoreIdentifier);
    if (it != m_objectStoreInfoCache.end()) {
        it->value.rename(newName);
    }

    return IDBError { };
}

IDBError Z_IDBStore::clearObjectStore(const IDBResourceIdentifier&, IDBObjectStoreIdentifier objectStoreIdentifier)
{
    LOG(IndexedDB, "Z_IDBStore::clearObjectStore - %" PRIu64, objectStoreIdentifier.toRawValue());

    uint8_t scanBuf[65536] { };
    auto recPrefix = makeKeyWithOS(0x03, objectStoreIdentifier.toRawValue());
    if (Z_IDBStore_ScanPrefix(recPrefix.span().data(), recPrefix.size(), scanBuf, sizeof(scanBuf)) == 0) {
        const uint8_t* sdata = scanBuf;
        const uint8_t* send = scanBuf + sizeof(scanBuf);
        while (sdata + 4 <= send) {
            uint32_t klen = readU32(sdata, send);
            if (!klen || sdata + klen > send)
                break;
            Z_IDBStore_Delete(sdata, klen);
            sdata += klen;
            if (sdata + 4 > send)
                break;
            uint32_t vlen = readU32(sdata, send);
            sdata += vlen;
        }
    }

    auto idxRecPrefix = makeKeyWithOS(0x05, objectStoreIdentifier.toRawValue());
    if (Z_IDBStore_ScanPrefix(idxRecPrefix.span().data(), idxRecPrefix.size(), scanBuf, sizeof(scanBuf)) == 0) {
        const uint8_t* sdata = scanBuf;
        const uint8_t* send = scanBuf + sizeof(scanBuf);
        while (sdata + 4 <= send) {
            uint32_t klen = readU32(sdata, send);
            if (!klen || sdata + klen > send)
                break;
            Z_IDBStore_Delete(sdata, klen);
            sdata += klen;
            if (sdata + 4 > send)
                break;
            uint32_t vlen = readU32(sdata, send);
            sdata += vlen;
        }
    }

    return IDBError { };
}

IDBError Z_IDBStore::addIndex(const IDBResourceIdentifier&, const IDBIndexInfo& info)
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
    Z_IDBStore_Put(key.span().data(), key.size(), val.span().data(), val.size());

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

IDBError Z_IDBStore::deleteIndex(const IDBResourceIdentifier&, IDBObjectStoreIdentifier objectStoreIdentifier, IDBIndexIdentifier indexIdentifier)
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
    Z_IDBStore_Delete(metaKey.span().data(), metaKey.size());

    uint8_t scanBuf[65536] { };
    auto idxRecPrefix = makeKeyWithOSAndIndex(0x05, rawOSID, rawIdxID);
    if (Z_IDBStore_ScanPrefix(idxRecPrefix.span().data(), idxRecPrefix.size(), scanBuf, sizeof(scanBuf)) == 0) {
        const uint8_t* sdata = scanBuf;
        const uint8_t* send = scanBuf + sizeof(scanBuf);
        while (sdata + 4 <= send) {
            uint32_t klen = readU32(sdata, send);
            if (!klen || sdata + klen > send)
                break;
            Z_IDBStore_Delete(sdata, klen);
            sdata += klen;
            if (sdata + 4 > send)
                break;
            uint32_t vlen = readU32(sdata, send);
            sdata += vlen;
        }
    }

    osInfo->deleteIndex(indexIdentifier);

    return IDBError { };
}

IDBError Z_IDBStore::renameIndex(const IDBResourceIdentifier&, IDBObjectStoreIdentifier objectStoreIdentifier, IDBIndexIdentifier indexIdentifier, const String& newName)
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
    Z_IDBStore_Put(key.span().data(), key.size(), val.span().data(), val.size());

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

IDBError Z_IDBStore::deleteRange(const IDBResourceIdentifier&, IDBObjectStoreIdentifier objectStoreIdentifier, const IDBKeyRangeData& range)
{
    LOG(IndexedDB, "Z_IDBStore::deleteRange");

    uint8_t scanBuf[65536] { };
    auto recPrefix = makeKeyWithOS(0x03, objectStoreIdentifier.toRawValue());
    if (Z_IDBStore_ScanPrefix(recPrefix.span().data(), recPrefix.size(), scanBuf, sizeof(scanBuf)) != 0)
        return IDBError { };

    const uint8_t* sdata = scanBuf;
    const uint8_t* send = scanBuf + sizeof(scanBuf);
    while (sdata + 4 <= send) {
        uint32_t klen = readU32(sdata, send);
        if (!klen || sdata + klen > send)
            break;

        const uint8_t* keyStart = sdata;
        sdata += klen;

        if (sdata + 4 > send)
            break;
        uint32_t vlen = readU32(sdata, send);
        sdata += vlen;

        size_t keyDataOffset = 1 + 8;
        size_t keyDataLen = klen > keyDataOffset ? klen - keyDataOffset : 0;
        if (keyDataLen > 0) {
            IDBKeyData storedKey;
            if (deserializeIDBKeyData(std::span { keyStart + keyDataOffset, static_cast<size_t>(keyDataLen) }, storedKey)) {
                if (range.isExactlyOneKey()) {
                    if (storedKey == range.lowerKey)
                        Z_IDBStore_Delete(keyStart, klen);
                } else if (range.containsKey(storedKey)) {
                    Z_IDBStore_Delete(keyStart, klen);
                }
            }
        }
    }

    return IDBError { };
}

IDBError Z_IDBStore::overwriteRecord(const IDBResourceIdentifier&, const IDBObjectStoreInfo& objectStoreInfo, const IDBKeyData& keyData, const IndexIDToIndexKeyMap& indexKeys, const IDBValue& value)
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

    Vector<uint8_t> val;
    const auto* dataPtr = value.data().data();
    if (dataPtr) {
        writeU32(val, dataPtr->size());
        if (dataPtr) val.append(dataPtr->span());
    } else {
        writeU32(val, 0);
    }

    Z_IDBStore_Put(fullKey.span().data(), fullKey.size(), val.span().data(), val.size());

    for (auto& entry : indexKeys) {
        uint64_t indexID = entry.key.toRawValue();
        const IndexKey& idxKey = entry.value;

        auto keys = idxKey.multiEntry();
        if (keys.isEmpty()) {
            auto oneKey = idxKey.asOneKey();
            if (!oneKey.isNull())
                keys.append(oneKey);
        }

        for (auto& ik : keys) {
            auto idxKeyBuf = serializeIDBKeyData(ik);
            if (!idxKeyBuf)
                continue;
            auto idxKeySpan = idxKeyBuf->span();

            Vector<uint8_t> idxFullKey;
            writeU64(idxFullKey, m_databaseID);
            idxFullKey.append(0x05);
            writeU64(idxFullKey, objectStoreInfo.identifier().toRawValue());
            writeU64(idxFullKey, indexID);
            idxFullKey.append(idxKeySpan);

            auto pkBuffer = serializeIDBKeyData(keyData);
            if (!pkBuffer)
                continue;
            auto pkSpan = pkBuffer->span();
            Vector<uint8_t> idxVal;
            writeU32(idxVal, pkSpan.size());
            idxVal.append(pkSpan);

            Z_IDBStore_Put(idxFullKey.span().data(), idxFullKey.size(), idxVal.span().data(), idxVal.size());
        }
    }

    return IDBError { };
}

IDBError Z_IDBStore::getRecord(const IDBResourceIdentifier&, IDBObjectStoreIdentifier objectStoreIdentifier, const IDBKeyRangeData& keyRange, IDBGetRecordDataType type, IDBGetResult& outValue)
{
    LOG(IndexedDB, "Z_IDBStore::getRecord");

    auto* objectStoreInfo = m_databaseInfo ? m_databaseInfo->infoForExistingObjectStore(objectStoreIdentifier) : nullptr;

    uint8_t scanBuf[65536] { };
    auto recPrefix = makeKeyWithOS(0x03, objectStoreIdentifier.toRawValue());
    if (Z_IDBStore_ScanPrefix(recPrefix.span().data(), recPrefix.size(), scanBuf, sizeof(scanBuf)) != 0)
        return IDBError { };

    const uint8_t* sdata = scanBuf;
    const uint8_t* send = scanBuf + sizeof(scanBuf);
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
        const uint8_t* vdata = sdata;
        sdata += vlen;

        const uint8_t* keyDataStart = storedFullKey + 1 + 8 + 8;
        size_t keyDataLen = storedFullKeyLen > (1 + 8 + 8) ? storedFullKeyLen - (1 + 8 + 8) : 0;

        if (!keyDataLen)
            continue;

        IDBKeyData storedKey;
        if (!deserializeIDBKeyData(std::span { keyDataStart, static_cast<size_t>(keyDataLen) }, storedKey))
            continue;

        bool keyMatches;
        if (keyRange.isExactlyOneKey())
            keyMatches = storedKey == keyRange.lowerKey;
        else
            keyMatches = keyRange.containsKey(storedKey);

        if (!keyMatches)
            continue;

        if (type == IDBGetRecordDataType::KeyOnly) {
            outValue = IDBGetResult(storedKey);
            return IDBError { };
        }

        const uint8_t* valData = vdata;
        const uint8_t* valEnd = vdata + vlen;
        uint32_t dataSize = readU32(valData, valEnd);
        if (dataSize && valData + dataSize <= valEnd) {
            auto buffer = ThreadSafeDataBuffer::copyData(std::span { valData, static_cast<size_t>(dataSize) });
            outValue = IDBGetResult(storedKey, buffer, objectStoreInfo ? objectStoreInfo->keyPath() : std::nullopt);
        } else {
            outValue = IDBGetResult(storedKey, ThreadSafeDataBuffer(), objectStoreInfo ? objectStoreInfo->keyPath() : std::nullopt);
        }
        return IDBError { };
    }

    outValue = IDBGetResult();
    return IDBError { };
}

static bool keyMatchesRange(const IDBKeyData& key, const IDBKeyRangeData& range)
{
    if (range.isExactlyOneKey())
        return key == range.lowerKey;
    return range.containsKey(key);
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

    uint8_t scanBuf[65536] { };
    auto idxRecPrefix = makeKeyWithOSAndIndex(0x05, objectStoreIdentifier.toRawValue(), indexIdentifier.toRawValue());
    if (Z_IDBStore_ScanPrefix(idxRecPrefix.span().data(), idxRecPrefix.size(), scanBuf, sizeof(scanBuf)) != 0)
        return IDBError { };

    const uint8_t* sdata = scanBuf;
    const uint8_t* send = scanBuf + sizeof(scanBuf);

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
        const uint8_t* vdata = sdata;
        sdata += vlen;

        size_t keyDataOffset = idxRecPrefix.size();
        size_t keyDataLen = storedFullKeyLen > keyDataOffset ? storedFullKeyLen - keyDataOffset : 0;
        if (!keyDataLen)
            continue;

        IDBKeyData indexKey;
        if (!deserializeIDBKeyData(std::span { storedFullKey + keyDataOffset, static_cast<size_t>(keyDataLen) }, indexKey))
            continue;

        if (!keyMatchesRange(indexKey, range))
            continue;

        const uint8_t* valEnd = vdata + vlen;
        const uint8_t* valData = vdata;
        uint32_t pkSize = readU32(valData, valEnd);
        IDBKeyData primaryKey;
        if (!pkSize || !deserializeIDBKeyData(std::span { valData, static_cast<size_t>(pkSize) }, primaryKey))
            continue;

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

    outValue = IDBGetResult();
    return IDBError { };
}

IDBError Z_IDBStore::getCount(const IDBResourceIdentifier&, IDBObjectStoreIdentifier objectStoreIdentifier, std::optional<IDBIndexIdentifier> indexIdentifier, const IDBKeyRangeData& range, uint64_t& outCount)
{
    LOG(IndexedDB, "Z_IDBStore::getCount");

    outCount = 0;

    if (indexIdentifier) {
        uint8_t scanBuf[65536] { };
        auto idxRecPrefix = makeKeyWithOSAndIndex(0x05, objectStoreIdentifier.toRawValue(), indexIdentifier->toRawValue());
        if (Z_IDBStore_ScanPrefix(idxRecPrefix.span().data(), idxRecPrefix.size(), scanBuf, sizeof(scanBuf)) != 0)
            return IDBError { };

        const uint8_t* sdata = scanBuf;
        const uint8_t* send = scanBuf + sizeof(scanBuf);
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
            sdata += vlen;

            size_t keyDataOffset = idxRecPrefix.size();
            size_t keyDataLen = storedFullKeyLen > keyDataOffset ? storedFullKeyLen - keyDataOffset : 0;
            if (!keyDataLen)
                continue;

            IDBKeyData storedKey;
            if (!deserializeIDBKeyData(std::span { storedFullKey + keyDataOffset, static_cast<size_t>(keyDataLen) }, storedKey))
                continue;

            if (!keyMatchesRange(storedKey, range))
                continue;

            outCount++;
        }
        return IDBError { };
    }

    if (!range.isExactlyOneKey()) {
        uint8_t scanBuf[65536] { };
        auto recPrefix = makeKeyWithOS(0x03, objectStoreIdentifier.toRawValue());
        if (Z_IDBStore_ScanPrefix(recPrefix.span().data(), recPrefix.size(), scanBuf, sizeof(scanBuf)) != 0)
            return IDBError { };

        const uint8_t* sdata = scanBuf;
        const uint8_t* send = scanBuf + sizeof(scanBuf);
        while (sdata + 4 <= send) {
            uint32_t klen = readU32(sdata, send);
            if (!klen || sdata + klen > send)
                break;
            sdata += klen;
            if (sdata + 4 > send)
                break;
            uint32_t vlen = readU32(sdata, send);
            sdata += vlen;
            outCount++;
        }
        return IDBError { };
    }

    auto keyBuffer = serializeIDBKeyData(range.lowerKey);
    if (!keyBuffer)
        return IDBError { UnknownError };

    auto span = keyBuffer->span();
    Vector<uint8_t> fullKey;
    writeU64(fullKey, m_databaseID);
    fullKey.append(0x03);
    writeU64(fullKey, objectStoreIdentifier.toRawValue());
    fullKey.append(span);

    uint8_t* outPtr = nullptr;
    size_t outLen = 0;
    if (Z_IDBStore_Get(fullKey.span().data(), fullKey.size(), &outPtr, &outLen) == 0 && outPtr && outLen > 0) {
        outCount = 1;
        Z_Free_Buffer(outPtr, outLen);
    } else if (outPtr) {
        Z_Free_Buffer(outPtr, outLen);
    }

    return IDBError { };
}

IDBError Z_IDBStore::generateKeyNumber(const IDBResourceIdentifier&, IDBObjectStoreIdentifier objectStoreIdentifier, uint64_t& keyNumber)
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
    Z_IDBStore_Put(genKey.span().data(), genKey.size(), newVal.span().data(), newVal.size());

    return IDBError { };
}

IDBError Z_IDBStore::revertGeneratedKeyNumber(const IDBResourceIdentifier&, IDBObjectStoreIdentifier objectStoreIdentifier, uint64_t keyNumber)
{
    LOG(IndexedDB, "Z_IDBStore::revertGeneratedKeyNumber");

    if (!keyNumber)
        return IDBError { };

    auto genKey = makeKeyWithOS(0x07, objectStoreIdentifier.toRawValue());
    auto newVal = packU64(keyNumber - 1);
    Z_IDBStore_Put(genKey.span().data(), genKey.size(), newVal.span().data(), newVal.size());

    return IDBError { };
}

IDBError Z_IDBStore::maybeUpdateKeyGeneratorNumber(const IDBResourceIdentifier&, IDBObjectStoreIdentifier objectStoreIdentifier, double newKeyNumber)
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
    Z_IDBStore_Put(genKey.span().data(), genKey.size(), val.span().data(), val.size());

    return IDBError { };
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
    if (Z_IDBStore_ScanPrefix_Dynamic(idxRecPrefix.span().data(), idxRecPrefix.size(), &scanBuf, &scanBufLen) != 0)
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
        const uint8_t* vdata = sdata;
        sdata += vlen;

        size_t keyDataOffset = idxRecPrefix.size();
        size_t keyDataLen = storedFullKeyLen > keyDataOffset ? storedFullKeyLen - keyDataOffset : 0;
        if (!keyDataLen)
            continue;

        IDBKeyData indexKey;
        if (!deserializeIDBKeyData(std::span { storedFullKey + keyDataOffset, static_cast<size_t>(keyDataLen) }, indexKey))
            continue;

        if (!keyMatchesRange(indexKey, range))
            continue;

        const uint8_t* valEnd = vdata + vlen;
        const uint8_t* valData = vdata;
        uint32_t pkSize = readU32(valData, valEnd);
        IDBKeyData primaryKey;
        if (!pkSize || !deserializeIDBKeyData(std::span { valData, static_cast<size_t>(pkSize) }, primaryKey))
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
            while (cursor.currentIndex >= 0 && cursor.currentIndex < static_cast<int64_t>(cursor.keys.size())) {
                bool duplicate = false;
                if (isForward && cursor.currentIndex > 0)
                    duplicate = cursor.keys[cursor.currentIndex] == cursor.keys[cursor.currentIndex - 1];
                else if (!isForward && cursor.currentIndex + 1 < static_cast<int64_t>(cursor.keys.size()))
                    duplicate = cursor.keys[cursor.currentIndex] == cursor.keys[cursor.currentIndex + 1];

                if (!duplicate)
                    break;

                if (isForward)
                    ++cursor.currentIndex;
                else
                    --cursor.currentIndex;
            }

            if (cursor.currentIndex < 0 || cursor.currentIndex >= static_cast<int64_t>(cursor.keys.size())) {
                cursor.done = true;
                return false;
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

IDBError Z_IDBStore::updateIndexRecordsWithIndexKey(const IDBResourceIdentifier&, const IDBIndexInfo& indexInfo, const IDBKeyData& key, const IndexKey& indexKey, std::optional<int64_t>)
{
    LOG(IndexedDB, "Z_IDBStore::updateIndexRecordsWithIndexKey");

    if (indexKey.isNull())
        return IDBError { };

    auto keys = indexKey.multiEntry();
    if (keys.isEmpty()) {
        auto oneKey = indexKey.asOneKey();
        if (!oneKey.isNull())
            keys.append(oneKey);
    }

    for (auto& ik : keys) {
        auto idxKeyBuf = serializeIDBKeyData(ik);
        if (!idxKeyBuf)
            continue;
        auto idxKeySpan = idxKeyBuf->span();

        Vector<uint8_t> idxFullKey;
        writeU64(idxFullKey, m_databaseID);
        idxFullKey.append(0x05);
        writeU64(idxFullKey, indexInfo.objectStoreIdentifier().toRawValue());
        writeU64(idxFullKey, indexInfo.identifier().toRawValue());
        idxFullKey.append(idxKeySpan);

        auto pkBuffer = serializeIDBKeyData(key);
        if (!pkBuffer)
            continue;
        auto pkSpan = pkBuffer->span();
        Vector<uint8_t> idxVal;
        writeU32(idxVal, pkSpan.size());
        idxVal.append(pkSpan);

        Z_IDBStore_Put(idxFullKey.span().data(), idxFullKey.size(), idxVal.span().data(), idxVal.size());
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
            Z_IDBStore_Delete(key.span().data(), key.size());
    }
    m_pendingVersionChange.clear();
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
