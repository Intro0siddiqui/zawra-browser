/*
 * Copyright (C) 2022 Apple Inc. All rights reserved.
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
#include "IDBStorageManager.h"

#include "IDBStorageRegistry.h"
#include "Logging.h"
#include <WebCore/IDBRequestData.h>
#include <WebCore/IDBServer.h>
#include <WebCore/MemoryIDBBackingStore.h>
#include <WebCore/SQLiteFileSystem.h>
#include <WebCore/SQLiteIDBBackingStore.h>
#include <WebCore/SQLiteMemoryIDBBackingStore.h>
#include <WebCore/StorageUtilities.h>
#include <WebCore/Z_IDBStore.h>
#include <algorithm>
#include <cstdint>
#include <cstring>
#include <span>
#include <utility>
#include <wtf/FileSystem.h>
#include <wtf/TZoneMalloc.h>

extern "C" {
// BrowserDB-backed IndexedDB registry enumeration (see Z_IDBStore).
// Filtered to exact topOrigin|clientOrigin prefix; buffer format:
// repeated (u32le name_len, name, u64le version).
int32_t Z_IDB_ListDatabases(const uint8_t* top_origin, size_t top_origin_len, const uint8_t* client_origin, size_t client_origin_len, uint8_t** out_ptr, size_t* out_len);
void Z_Free_Buffer(uint8_t* ptr, size_t len);
}

namespace WebKit {

WTF_MAKE_TZONE_ALLOCATED_IMPL(IDBStorageManager);

static bool migrateOriginDataImpl(const String& oldOriginDirectory, const String& newOriginDirectory, Function<String(const String&)>&& createFileNameFunction)
{
    if (oldOriginDirectory.isEmpty() || !FileSystem::fileExists(oldOriginDirectory))
        return true;

    auto fileNames = FileSystem::listDirectory(oldOriginDirectory);
    if (fileNames.isEmpty()) {
        FileSystem::deleteEmptyDirectory(oldOriginDirectory);
        return true;
    }

    FileSystem::makeAllDirectories(newOriginDirectory);
    bool allMoved = true;
    for (auto& name : fileNames) {
        // This is an origin directory for third-party data.
        if (auto origin = WebCore::SecurityOriginData::fromDatabaseIdentifier(name))
            continue;

        // Do not overwrite existing files.
        auto newPath = FileSystem::pathByAppendingComponent(newOriginDirectory, createFileNameFunction(name));
        if (FileSystem::fileExists(newPath))
            continue;

        auto oldPath = FileSystem::pathByAppendingComponent(oldOriginDirectory, name);
        allMoved &= FileSystem::moveFile(oldPath, newPath);
    }

    FileSystem::deleteEmptyDirectory(oldOriginDirectory);
    return allMoved;
}

void IDBStorageManager::createVersionDirectoryIfNeeded(const String& rootDirectory)
{
    if (rootDirectory.isEmpty())
        return;

    bool oldVersionDirectoryExists = false;
    Vector<String> oldVersionNames;
    auto fileNames = FileSystem::listDirectory(rootDirectory);
    for (auto& name : fileNames) {
        if (name == "v0"_s)
            oldVersionDirectoryExists = true;
        if (name != "v0"_s && name != "v1"_s) {
            if (auto origin = WebCore::SecurityOriginData::fromDatabaseIdentifier(name))
                oldVersionNames.append(name);
        }
    }

    if (oldVersionNames.isEmpty() && !oldVersionDirectoryExists)
        return;

    // Delete file or symlink named v0.
    auto oldVersionDirectory = FileSystem::pathByAppendingComponent(rootDirectory, "v0"_s);
    if (auto fileType = FileSystem::fileType(oldVersionDirectory)) {
        // v0 should not be a file in normal case.
        if (*fileType == FileSystem::FileType::Regular) {
            FileSystem::deleteFile(oldVersionDirectory);
            oldVersionDirectoryExists = false;
        } else if (*fileType == FileSystem::FileType::SymbolicLink) {
            FileSystem::deleteNonEmptyDirectory(oldVersionDirectory);
            oldVersionDirectoryExists = false;
        }
    }

    if (oldVersionNames.isEmpty()) {
        if (oldVersionDirectoryExists)
            FileSystem::deleteEmptyDirectory(oldVersionDirectory);
        return;
    }

    // Migrate data to v0 directory.
    if (!oldVersionDirectoryExists)
        FileSystem::makeAllDirectories(oldVersionDirectory);

    for (auto& name : oldVersionNames) {
        auto oldPath = FileSystem::pathByAppendingComponent(rootDirectory, name);
        auto newPath = FileSystem::pathByAppendingComponent(oldVersionDirectory, name);
        FileSystem::moveFile(oldPath, newPath);
    }
}

String IDBStorageManager::idbStorageOriginDirectory(const String& rootDirectory, const WebCore::ClientOrigin& origin)
{
    if (rootDirectory.isEmpty())
        return emptyString();

    auto originDirectory = WebCore::IDBDatabaseIdentifier::optionalDatabaseDirectoryRelativeToRoot(origin, rootDirectory, "v1"_s);
    if (originDirectory.isEmpty())
        return emptyString();

    auto oldOriginDirectory = WebCore::IDBDatabaseIdentifier::optionalDatabaseDirectoryRelativeToRoot(origin, rootDirectory, "v0"_s);
    if (oldOriginDirectory.isEmpty())
        return emptyString();

    migrateOriginDataImpl(oldOriginDirectory, originDirectory, [](const String& name) {
        return WebCore::SQLiteFileSystem::computeHashForFileName(WebCore::IDBServer::SQLiteIDBBackingStore::decodeDatabaseName(name));
    });

    return originDirectory;
}

uint64_t IDBStorageManager::idbStorageSize(const String& originDirectory)
{
    if (originDirectory.isEmpty())
        return 0;

    return WebCore::IDBServer::SQLiteIDBBackingStore::databasesSizeForDirectory(originDirectory);
}

static void getOriginsForVersion(const String& versionPath, HashSet<WebCore::ClientOrigin>& origins)
{
    for (auto& topDatabaseIdentifier : FileSystem::listDirectory(versionPath)) {
        auto topOrigin = WebCore::SecurityOriginData::fromDatabaseIdentifier(topDatabaseIdentifier);
        if (!topOrigin)
            continue;

        auto topOriginDirectory = FileSystem::pathByAppendingComponent(versionPath, topDatabaseIdentifier);
        for (auto& databaseIdentifier : FileSystem::listDirectory(topOriginDirectory)) {
            auto originDirectory = FileSystem::pathByAppendingComponent(topOriginDirectory, databaseIdentifier);
            if (FileSystem::deleteEmptyDirectory(originDirectory))
                continue;

            auto clientOrigin = WebCore::SecurityOriginData::fromDatabaseIdentifier(databaseIdentifier);
            // This is not origin directory, but may be database directory.
            if (!clientOrigin) {
                origins.add(WebCore::ClientOrigin { *topOrigin, *topOrigin });
                continue;
            }

            origins.add(WebCore::ClientOrigin { *topOrigin, *clientOrigin });
        }

        // We may have deleted empty children directories above, which make this directory empty.
        FileSystem::deleteEmptyDirectory(topOriginDirectory);
    }
}

HashSet<WebCore::ClientOrigin> IDBStorageManager::originsOfIDBStorageData(const String& rootDirectory)
{
    HashSet<WebCore::ClientOrigin> origins;
    if (rootDirectory.isEmpty())
        return origins;

    getOriginsForVersion(FileSystem::pathByAppendingComponent(rootDirectory, "v0"_s), origins);
    getOriginsForVersion(FileSystem::pathByAppendingComponent(rootDirectory, "v1"_s), origins);

    return origins;
}

bool IDBStorageManager::migrateOriginData(const String& oldOriginDirectory, const String& newOriginDirectory)
{
    return migrateOriginDataImpl(oldOriginDirectory, newOriginDirectory, [](const String& name) {
        return name;
    });
}

IDBStorageManager::IDBStorageManager(const String& path, IDBStorageRegistry& registry, QuotaCheckFunction&& quotaCheckFunction, bool useSQLiteMemoryBackingStore)
    : m_path(path)
    , m_registry(registry)
    , m_quotaCheckFunction(std::move(quotaCheckFunction))
    , m_useSQLiteMemoryBackingStore(useSQLiteMemoryBackingStore)
{
}

IDBStorageManager::~IDBStorageManager()
{
    m_isClosing = true;
    for (auto& database : m_databases.values())
        database->immediateClose();
}

bool IDBStorageManager::isActive() const
{
    return !m_databases.isEmpty();
}

bool IDBStorageManager::hasDataInMemory() const
{
    return std::ranges::any_of(m_databases.values(), [&](auto& database) {
        return database->hasDataInMemory();
    });
}

void IDBStorageManager::closeDatabasesForDeletion()
{
    for (auto& database : m_databases.values())
        database->immediateClose();

    m_databases.clear();
}

void IDBStorageManager::stopDatabaseActivitiesForSuspend()
{
    if (m_path.isEmpty())
        return;

    for (auto& database : m_databases.values()) {
        // Only stop databases with non-ephemeral backing store that can hold database file lock.
        if (!database->identifier().isTransient())
            database->abortActiveTransactions();
    }
}

WebCore::IDBServer::UniqueIDBDatabase& IDBStorageManager::getOrCreateUniqueIDBDatabase(const WebCore::IDBDatabaseIdentifier& identifier)
{
    auto addResult = m_databases.add(identifier, nullptr);
    if (addResult.isNewEntry)
        addResult.iterator->value = makeUnique<WebCore::IDBServer::UniqueIDBDatabase>(*this, identifier);

    return *addResult.iterator->value;
}

void IDBStorageManager::openDatabase(WebCore::IDBServer::IDBConnectionToClient& connectionToClient, const WebCore::IDBOpenRequestData& requestData)
{
    CheckedRef database = getOrCreateUniqueIDBDatabase(requestData.databaseIdentifier());
    database->openDatabaseConnection(connectionToClient, requestData);
}

void IDBStorageManager::deleteDatabase(WebCore::IDBServer::IDBConnectionToClient& connectionToClient, const WebCore::IDBOpenRequestData& requestData)
{
    WebCore::IDBDatabaseIdentifier databaseIdentifier;
    {
        CheckedRef database = getOrCreateUniqueIDBDatabase(requestData.databaseIdentifier());
        database->handleDelete(connectionToClient, requestData);

        // This database is created for deletion.
        if (!database->tryClose())
            return;
        databaseIdentifier = database->identifier();
    }
    m_databases.remove(databaseIdentifier);
}

Vector<WebCore::IDBDatabaseNameAndVersion> IDBStorageManager::getAllDatabaseNamesAndVersions()
{
    Vector<WebCore::IDBDatabaseNameAndVersion> result;
    HashSet<String> seenNames;
    for (auto& database : m_databases.values()) {
        if (auto nameAndVersion = database->nameAndVersion()) {
            if (seenNames.add(nameAndVersion->name).isNewEntry)
                result.append(std::move(*nameAndVersion));
        }
    }

    // Enumerate persisted databases for this ClientOrigin from the BrowserDB
    // registry ("zawra_idb_registry:<topOrigin>|<clientOrigin>|" keys written
    // by Z_IDBStore). Resolve topOrigin and clientOrigin database identifiers
    // in order: (1) an already-open database's identifier, (2) the unified
    // OriginStorageManager sibling "origin" file (<originDir>/origin next to
    // <originDir>/IndexedDB), and (3) legacy <root>/v1/<topId>[/<clientId>]
    // path-component parsing. Never enumerate cross-origin.
    String topOriginId;
    String clientOriginId;
    if (!m_databases.isEmpty()) {
        const auto& origin = m_databases.begin()->key.origin();
        topOriginId = origin.topOrigin.databaseIdentifier();
        clientOriginId = origin.clientOrigin.databaseIdentifier();
    }
    if ((topOriginId.isEmpty() || clientOriginId.isEmpty()) && !m_path.isEmpty()) {
        auto originDirectory = FileSystem::parentPath(m_path);
        if (!originDirectory.isEmpty()) {
            auto originFile = FileSystem::pathByAppendingComponent(originDirectory, "origin"_s);
            if (auto origin = WebCore::StorageUtilities::readOriginFromFile(originFile)) {
                topOriginId = origin->topOrigin.databaseIdentifier();
                clientOriginId = origin->clientOrigin.databaseIdentifier();
            }
        }
    }
    if ((topOriginId.isEmpty() || clientOriginId.isEmpty()) && !m_path.isEmpty()) {
        Vector<String> pathParts;
        for (auto part : m_path.split('/')) {
            if (!part.isEmpty())
                pathParts.append(part);
        }
        if (!pathParts.isEmpty()) {
            const auto& lastPart = pathParts.last();
            if (WebCore::SecurityOriginData::fromDatabaseIdentifier(lastPart)) {
                clientOriginId = lastPart;
                if (pathParts.size() >= 2 && WebCore::SecurityOriginData::fromDatabaseIdentifier(pathParts[pathParts.size() - 2]))
                    topOriginId = pathParts[pathParts.size() - 2];
                else
                    topOriginId = lastPart;
            }
        }
    }

    // Buffer format: repeated (u32le name_len, name, u64le version).
    if (!m_path.isEmpty() && !topOriginId.isEmpty() && !clientOriginId.isEmpty()) {
        auto topUtf8 = topOriginId.utf8();
        auto clientUtf8 = clientOriginId.utf8();
        uint8_t* buf = nullptr;
        size_t bufLen = 0;
        if (Z_IDB_ListDatabases(
                reinterpret_cast<const uint8_t*>(topUtf8.data()), topUtf8.length(),
                reinterpret_cast<const uint8_t*>(clientUtf8.data()), clientUtf8.length(),
                &buf, &bufLen) == 0 && buf) {
            const uint8_t* data = buf;
            const uint8_t* const end = buf + bufLen;
            while (end - data >= 4 + 8) {
                uint32_t nameLen = 0;
                std::memcpy(&nameLen, data, sizeof(nameLen));
                data += sizeof(nameLen);
                if (nameLen > static_cast<size_t>(end - data) - 8)
                    break;
                String name = String::fromUTF8(std::span { data, static_cast<size_t>(nameLen) });
                data += nameLen;
                uint64_t version = 0;
                std::memcpy(&version, data, sizeof(version));
                data += sizeof(version);

                if (name.isNull() || !seenNames.add(name).isNewEntry)
                    continue;
                result.append(WebCore::IDBDatabaseNameAndVersion { std::move(name), version });
            }
            Z_Free_Buffer(buf, bufLen);
        }
    }

    return result;
}

void IDBStorageManager::openDBRequestCancelled(const WebCore::IDBOpenRequestData& requestData)
{
    WebCore::IDBDatabaseIdentifier databaseIdentifier;
    {
        CheckedPtr database = m_databases.get(requestData.databaseIdentifier());
        if (!database)
            return;

        database->openDBRequestCancelled(requestData.requestIdentifier());

        // Database becomes idle after request is cancelled.
        if (!database->tryClose())
            return;
        databaseIdentifier = database->identifier();
    }
    m_databases.remove(databaseIdentifier);
}

void IDBStorageManager::registerConnection(WebCore::IDBServer::UniqueIDBDatabaseConnection& connection)
{
    m_registry->registerConnection(connection);
}

void IDBStorageManager::unregisterConnection(WebCore::IDBServer::UniqueIDBDatabaseConnection& connection)
{
    m_registry->unregisterConnection(connection);
}

void IDBStorageManager::registerTransaction(WebCore::IDBServer::UniqueIDBDatabaseTransaction& transaction)
{
    m_registry->registerTransaction(transaction);
}

void IDBStorageManager::unregisterTransaction(WebCore::IDBServer::UniqueIDBDatabaseTransaction& transaction)
{
    m_registry->unregisterTransaction(transaction);
}

std::unique_ptr<WebCore::IDBServer::IDBBackingStore> IDBStorageManager::createBackingStore(const WebCore::IDBDatabaseIdentifier& identifier)
{
    if (m_path.isEmpty() || identifier.isTransient()) {
        // Ephemeral/transient databases must not touch persistent storage;
        // the stock in-memory store is fully functional.
        return makeUnique<WebCore::IDBServer::MemoryIDBBackingStore>(identifier);
    }

    // Zawra: SQLiteIDBBackingStore is an inert stub (zero-SQLite policy);
    // persistence goes through the BrowserDB-backed Z_IDBStore.
    return makeUnique<WebCore::IDBServer::Z_IDBStore>(identifier);
}

void IDBStorageManager::requestSpace(const WebCore::ClientOrigin&, uint64_t size, CompletionHandler<void(bool)>&& completionHandler)
{
    if (m_isClosing)
        return completionHandler(size ? false : true);
    m_quotaCheckFunction(size, std::move(completionHandler));
}

void IDBStorageManager::handleLowMemoryWarning()
{
    for (auto& database : m_databases.values())
        database->handleLowMemoryWarning();
}

void IDBStorageManager::tryCloseDatabase(const WebCore::IDBDatabaseIdentifier& identifier)
{
    bool closed = false;
    if (CheckedPtr database = m_databases.get(identifier))
        closed = database->tryClose();

    if (closed) {
        RELEASE_LOG(IndexedDB, "%p - IDBStorageManager::tryCloseDatabase: Closed database", this);
        m_databases.remove(identifier);
    }
}

} // namespace WebKit
