/*
 * Copyright (C) 2008-2021 Apple Inc. All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions
 * are met:
 * 1. Redistributions of source code must retain the above copyright
 *    notice, this list of conditions and the following disclaimer.
 * 2. Redistributions in binary form must reproduce the above copyright
 *    notice, this list of conditions and the following disclaimer in the
 *    documentation and/or other materials provided with the distribution.
 *
 * THIS SOFTWARE IS PROVIDED BY APPLE INC. AND ITS CONTRIBUTORS ``AS IS''
 * AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
 * THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
 * PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL APPLE INC. OR ITS CONTRIBUTORS
 * BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
 * CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
 * SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
 * INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
 * CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
 * ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF
 * THE POSSIBILITY OF SUCH DAMAGE.
 */

#include "config.h"
#include "BrowserDBStorageArea.h"

#include "Logging.h"
#include <WebCore/ZawraStorageBridge.h>
#include <utility>
#include <wtf/TZoneMallocInlines.h>
#include <wtf/WorkQueue.h>

namespace WebKit {

WTF_MAKE_TZONE_ALLOCATED_IMPL(BrowserDBStorageArea);

constexpr unsigned maximumSizeForValuesKeptInMemory { 1 * KB };

Ref<BrowserDBStorageArea> BrowserDBStorageArea::create(unsigned quota, const WebCore::ClientOrigin& origin, Ref<WorkQueue>&& workQueue)
{
    return adoptRef(*new BrowserDBStorageArea(quota, origin, std::move(workQueue)));
}

BrowserDBStorageArea::BrowserDBStorageArea(unsigned quota, const WebCore::ClientOrigin& origin, Ref<WorkQueue>&& workQueue)
    : StorageAreaBase(quota, origin)
    , m_queue(std::move(workQueue))
{
    ASSERT(!isMainRunLoop());
    WebCore::ZSB::hashString(origin.clientOrigin.databaseIdentifier(), m_originHashHi, m_originHashLo);
}

BrowserDBStorageArea::~BrowserDBStorageArea() = default;

void BrowserDBStorageArea::close()
{
    m_cache = std::nullopt;
    m_cacheSize = std::nullopt;
}

bool BrowserDBStorageArea::isEmpty()
{
    if (m_cache)
        return m_cache->isEmpty();
    auto items = allItems();
    return items.isEmpty();
}

void BrowserDBStorageArea::clear()
{
    ASSERT(!isMainRunLoop());

    close();
    WebCore::ZSB::clearData(m_originHashHi, m_originHashLo);
    notifyListenersAboutClear();
}

Expected<String, StorageError> BrowserDBStorageArea::getItem(const String& key)
{
    if (key.isNull())
        return makeUnexpected(StorageError::ItemNotFound);

    if (m_cache) {
        auto iterator = m_cache->find(key);
        if (iterator != m_cache->end()) {
            if (auto* valueString = std::get_if<String>(&iterator->value)) {
                if (valueString->isNull())
                    return makeUnexpected(StorageError::ItemNotFound);
                return *valueString;
            }
        }
        // Cache miss: m_cache may have been engaged empty by allItems()
        // (e.g. hydration raced a partially-visible DB) — fall through to
        // the database instead of poisoning the lookup with ItemNotFound.
        auto dbValue = getItemFromDatabase(key);
        if (dbValue.has_value())
            updateCacheIfNeeded(key, dbValue.value());
        return dbValue;
    }

    return getItemFromDatabase(key);
}

Expected<String, StorageError> BrowserDBStorageArea::getItemFromDatabase(const String& key)
{
    if (key.isNull())
        return makeUnexpected(StorageError::ItemNotFound);

    String value = WebCore::ZSB::getData(m_originHashHi, m_originHashLo, key);
    if (value.isNull())
        return makeUnexpected(StorageError::ItemNotFound);

    return value;
}

HashMap<String, String> BrowserDBStorageArea::allItems()
{
    ASSERT(!isMainRunLoop());

    HashMap<String, String> items = WebCore::ZSB::getAllData(m_originHashHi, m_originHashLo);

    m_cache = HashMap<String, Value> { };
    m_cacheSize = 0;

    for (auto& item : items) {
        if (!item.key.isNull() && !item.value.isNull())
            updateCacheIfNeeded(item.key, item.value);
    }

    return items;
}

Expected<void, StorageError> BrowserDBStorageArea::setItem(std::optional<IPC::Connection::UniqueID> connection, std::optional<StorageAreaImplIdentifier> storageAreaImplID, String&& key, String&& value, const String& urlString)
{
    ASSERT(!isMainRunLoop());

    if (key.isNull())
        return makeUnexpected(StorageError::Database);

    if (!requestSpace(key, value))
        return makeUnexpected(StorageError::QuotaExceeded);

    String oldValue;
    if (auto valueOrError = getItem(key))
        oldValue = valueOrError.value();

    WebCore::ZSB::storeDataWithTTL(m_originHashHi, m_originHashLo, key, value, 0);

    if (connection && storageAreaImplID)
        dispatchEvents(*connection, *storageAreaImplID, key, oldValue, value, urlString);
    updateCacheIfNeeded(key, value);

    return { };
}

Expected<void, StorageError> BrowserDBStorageArea::removeItem(IPC::Connection::UniqueID connection, StorageAreaImplIdentifier storageAreaImplID, const String& key, const String& urlString)
{
    ASSERT(!isMainRunLoop());

    if (key.isNull())
        return makeUnexpected(StorageError::ItemNotFound);

    String oldValue;
    if (auto valueOrError = getItem(key))
        oldValue = valueOrError.value();
    else
        return makeUnexpected(StorageError::ItemNotFound);

    WebCore::ZSB::removeData(m_originHashHi, m_originHashLo, key);

    dispatchEvents(connection, storageAreaImplID, key, oldValue, String(), urlString);
    updateCacheIfNeeded(key, { });

    return { };
}

Expected<void, StorageError> BrowserDBStorageArea::clear(IPC::Connection::UniqueID connection, StorageAreaImplIdentifier storageAreaImplID, const String& urlString)
{
    ASSERT(!isMainRunLoop());

    // Note: an engaged-but-empty cache does not imply an empty database
    // (the cache can be engaged empty by allItems() before hydration),
    // so always clear the database below instead of short-circuiting.

    if (m_cache) {
        m_cache->clear();
        m_cacheSize = 0;
    }

    WebCore::ZSB::clearData(m_originHashHi, m_originHashLo);

    dispatchEvents(connection, storageAreaImplID, String(), String(), String(), urlString);

    return { };
}

void BrowserDBStorageArea::commitTransactionIfNecessary()
{
    // The NetworkProcess never flushes on exit, and the UIProcess shutdown
    // flush truncates the shared WAL — flush write SSTs now, while alive.
    WebCore::ZSB::flushStorage();
}

void BrowserDBStorageArea::handleLowMemoryWarning()
{
    m_cache = std::nullopt;
    m_cacheSize = std::nullopt;
}

void BrowserDBStorageArea::updateCacheIfNeeded(const String& key, const String& value)
{
    if (key.isNull() || !m_cache)
        return;

    ASSERT(m_cacheSize);
    auto iter = m_cache->find(key);
    bool itemExists = iter != m_cache->end();
    unsigned oldKeySize = 0;
    unsigned oldValueSize = 0;
    unsigned keySize = key.sizeInBytes();
    unsigned valueSize = value.sizeInBytes();
    if (itemExists) {
        oldKeySize = iter->key.sizeInBytes();
        if (auto* size = std::get_if<unsigned>(&iter->value))
            oldValueSize = *size;
        else if (auto* val = std::get_if<String>(&iter->value))
            oldValueSize = val->sizeInBytes();
    }

    CheckedUint32 newCacheSize = *m_cacheSize;
    if (value.isNull()) {
        m_cache->remove(key);
        newCacheSize -= oldKeySize;
        newCacheSize -= oldValueSize;
    } else {
        if (valueSize > maximumSizeForValuesKeptInMemory)
            m_cache->set(key, valueSize);
        else
            m_cache->set(key, value);
        newCacheSize -= oldKeySize;
        newCacheSize -= oldValueSize;
        newCacheSize += itemExists ? oldKeySize : keySize;
        newCacheSize += valueSize;
    }

    if (newCacheSize.hasOverflowed()) {
        RELEASE_LOG_ERROR(Storage, "BrowserDBStorageArea::updateCacheIfNeeded newCacheSize has overflowed: cacheSize - %u, oldKeySize - %u, oldValueSize - %u, keySize - %u, valueSize - %u, will recompute", *m_cacheSize, oldKeySize, oldValueSize, keySize, valueSize);
        newCacheSize = 0;
        for (auto& value : m_cache->values()) {
            if (auto* size = std::get_if<unsigned>(&value))
                newCacheSize += *size;
            else if (auto* val = std::get_if<String>(&value))
                newCacheSize += val->sizeInBytes();
        }
    }

    m_cacheSize = newCacheSize;
}

bool BrowserDBStorageArea::requestSpace(const String& key, const String& value)
{
    if (key.isNull())
        return false;
    if (!m_cache)
        return key.sizeInBytes() + value.sizeInBytes() <= quota();
    if (value.isNull())
        return true;
    CheckedUint32 newCacheSize = *m_cacheSize;
    auto iter = m_cache->find(key);
    if (iter == m_cache->end())
        newCacheSize += key.sizeInBytes();
    else {
        unsigned oldValueSize = 0;
        if (auto* size = std::get_if<unsigned>(&iter->value))
            oldValueSize = *size;
        else if (auto* val = std::get_if<String>(&iter->value))
            oldValueSize = val->sizeInBytes();
        newCacheSize -= oldValueSize;
    }
    newCacheSize += value.sizeInBytes();
    if (newCacheSize.hasOverflowed())
        return false;
    return newCacheSize <= quota();
}

} // namespace WebKit
