/*
 * Copyright (C) 2023 Apple Inc. All rights reserved.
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
#include "SWRegistrationDatabase.h"

#include "ClientOrigin.h"
#include "ContentSecurityPolicyResponseHeaders.h"
#include "CrossOriginEmbedderPolicy.h"
#include "Logging.h"
#if 0
#include "SQLiteDatabase.h"
#include "SQLiteFileSystem.h"
#include "SQLiteStatement.h"
#include "SQLiteStatementAutoResetScope.h"
#include "SQLiteTransaction.h"
#endif
#include "SWScriptStorage.h"
#include "ZSWRegBridge.h"
#include "ServiceWorkerClientData.h"
#include "ServiceWorkerContextData.h"
#include "ServiceWorkerRegistrationKey.h"
#include "WebCorePersistentCoders.h"
#include "WorkerType.h"
#include <wtf/TZoneMallocInlines.h>
#include <wtf/dtoa.h>
#include <wtf/text/StringBuilder.h>
#include <wtf/text/StringToIntegerConversion.h>
#include <wtf/persistence/PersistentCoders.h>
#include <wtf/persistence/PersistentDecoder.h>

namespace WebCore {

WTF_MAKE_TZONE_ALLOCATED_IMPL(SWRegistrationDatabase);

String SWRegistrationDatabase::databaseFilePath(const String& directory)
{
    if (directory.isEmpty())
        return emptyString();

    return FileSystem::pathByAppendingComponent(directory, makeString("ServiceWorkerRegistrations-"_s, SWRegistrationDatabase::schemaVersion, ".sqlite3"_s));
}

#if 0
static constexpr auto scriptVersion = "V1"_s;
#define RECORDS_TABLE_SCHEMA_PREFIX "CREATE TABLE "
#define RECORDS_TABLE_SCHEMA_SUFFIX "(" \
    "key TEXT NOT NULL ON CONFLICT FAIL UNIQUE ON CONFLICT REPLACE" \
    ", origin TEXT NOT NULL ON CONFLICT FAIL" \
    ", scopeURL TEXT NOT NULL ON CONFLICT FAIL" \
    ", topOrigin TEXT NOT NULL ON CONFLICT FAIL" \
    ", lastUpdateCheckTime DOUBLE NOT NULL ON CONFLICT FAIL" \
    ", updateViaCache TEXT NOT NULL ON CONFLICT FAIL" \
    ", scriptURL TEXT NOT NULL ON CONFLICT FAIL" \
    ", workerType TEXT NOT NULL ON CONFLICT FAIL" \
    ", contentSecurityPolicy BLOB NOT NULL ON CONFLICT FAIL" \
    ", crossOriginEmbedderPolicy BLOB NOT NULL ON CONFLICT FAIL" \
    ", referrerPolicy TEXT NOT NULL ON CONFLICT FAIL" \
    ", scriptResourceMap BLOB NOT NULL ON CONFLICT FAIL" \
    ", certificateInfo BLOB NOT NULL ON CONFLICT FAIL" \
    ", preloadState BLOB NOT NULL ON CONFLICT FAIL" \
    ")"_s;

static String databaseFilePath(const String& directory)
{
    if (directory.isEmpty())
        return emptyString();

    return FileSystem::pathByAppendingComponent(directory, makeString("ServiceWorkerRegistrations-", SWRegistrationDatabase::schemaVersion, ".sqlite3"));
}
#endif

static String scriptDirectoryPath(const String& directory)
{
    if (directory.isEmpty())
        return emptyString();

    return FileSystem::pathByAppendingComponent(directory, "Scripts"_s);
}

static String scriptVersionDirectoryPath(const String& directory)
{
    auto scriptDirectory = scriptDirectoryPath(directory);
    if (scriptDirectory.isEmpty())
        return emptyString();

    return FileSystem::pathByAppendingComponent(scriptDirectory, "V1"_s);
}

#if 0
static ASCIILiteral convertUpdateViaCacheToString(ServiceWorkerUpdateViaCache update)
{
    switch (update) {
    case ServiceWorkerUpdateViaCache::Imports:
        return "Imports"_s;
    case ServiceWorkerUpdateViaCache::All:
        return "All"_s;
    case ServiceWorkerUpdateViaCache::None:
        return "None"_s;
    }

    RELEASE_ASSERT_NOT_REACHED();
}

static std::optional<ServiceWorkerUpdateViaCache> convertStringToUpdateViaCache(const String& update)
{
    if (update == "Imports"_s)
        return ServiceWorkerUpdateViaCache::Imports;
    if (update == "All"_s)
        return ServiceWorkerUpdateViaCache::All;
    if (update == "None"_s)
        return ServiceWorkerUpdateViaCache::None;

    return std::nullopt;
}

static ASCIILiteral convertWorkerTypeToString(WorkerType workerType)
{
    switch (workerType) {
    case WorkerType::Classic:
        return "Classic"_s;
    case WorkerType::Module:
        return "Module"_s;
    }

    RELEASE_ASSERT_NOT_REACHED();
}


static std::optional<WorkerType> convertStringToWorkerType(const String& type)
{
    if (type == "Classic"_s)
        return WorkerType::Classic;
    if (type == "Module"_s)
        return WorkerType::Module;

    return std::nullopt;
}

static ASCIILiteral currentRecordsTableSchema()
{
    return RECORDS_TABLE_SCHEMA_PREFIX "Records" RECORDS_TABLE_SCHEMA_SUFFIX;
}

static ASCIILiteral currentRecordsTableSchemaAlternate()
{
    return RECORDS_TABLE_SCHEMA_PREFIX "\"Records\"" RECORDS_TABLE_SCHEMA_SUFFIX;
}
#endif

static HashMap<URL, ImportedScriptAttributes> stripScriptSources(const MemoryCompactRobinHoodHashMap<URL, ServiceWorkerContextData::ImportedScript>& map)
{
    HashMap<URL, ImportedScriptAttributes> mapWithoutScripts;
    for (auto& pair : map)
        mapWithoutScripts.add(pair.key, ImportedScriptAttributes { pair.value.responseURL, pair.value.mimeType });
    return mapWithoutScripts;
}

static MemoryCompactRobinHoodHashMap<URL, ServiceWorkerContextData::ImportedScript> populateScriptSourcesFromDisk(SWScriptStorage& scriptStorage, const ServiceWorkerRegistrationKey& registrationKey, HashMap<URL, ImportedScriptAttributes>&& map)
{
    MemoryCompactRobinHoodHashMap<URL, ServiceWorkerContextData::ImportedScript> importedScripts;
    for (auto& pair : map) {
        auto importedScript = scriptStorage.retrieve(registrationKey, pair.key);
        if (!importedScript) {
            RELEASE_LOG_ERROR(ServiceWorker, "RegistrationDatabase::populateScriptSourcesFromDisk: Failed to retrieve imported script for %s from disk", pair.key.string().utf8().data());
            continue;
        }
        importedScripts.add(pair.key, ServiceWorkerContextData::ImportedScript { WTF::move(importedScript), WTF::move(pair.value.responseURL), WTF::move(pair.value.mimeType) });
    }
    return importedScripts;
}

static String hexEncode(std::span<const uint8_t> data)
{
    static constexpr ASCIILiteral hexDigits = "0123456789abcdef"_s;
    StringBuilder builder;
    builder.reserveCapacity(data.size() * 2);
    for (auto byte : data) {
        builder.append(hexDigits[byte >> 4]);
        builder.append(hexDigits[byte & 0xF]);
    }
    return builder.toString();
}

static std::optional<Vector<uint8_t>> hexDecode(const String& hex)
{
    if (hex.length() % 2)
        return std::nullopt;

    auto nibble = [](UChar character) -> std::optional<uint8_t> {
        if (character >= '0' && character <= '9')
            return static_cast<uint8_t>(character - '0');
        if (character >= 'a' && character <= 'f')
            return static_cast<uint8_t>(character - 'a' + 10);
        return std::nullopt;
    };

    Vector<uint8_t> bytes;
    bytes.reserveInitialCapacity(hex.length() / 2);
    for (size_t i = 0; i < hex.length(); i += 2) {
        auto high = nibble(hex[i]);
        auto low = nibble(hex[i + 1]);
        if (!high || !low)
            return std::nullopt;
        bytes.append(static_cast<uint8_t>((*high << 4) | *low));
    }
    return bytes;
}

static String hexEncodeUTF8(const String& value)
{
    auto utf8 = value.utf8();
    return hexEncode(std::span { reinterpret_cast<const uint8_t*>(utf8.data()), utf8.length() });
}

static std::optional<String> hexDecodeUTF8(const String& hex)
{
    auto bytes = hexDecode(hex);
    if (!bytes)
        return std::nullopt;
    if (bytes->isEmpty())
        return emptyString();
    auto decoded = String::fromUTF8(bytes->span());
    if (decoded.isNull())
        return std::nullopt;
    return decoded;
}

template<typename T>
static String encodePersistenceHex(const T& value)
{
    WTF::Persistence::Encoder encoder;
    encoder << value;
    return hexEncode(encoder.span());
}

template<typename T>
static std::optional<T> decodePersistenceHex(const String& hex)
{
    auto bytes = hexDecode(hex);
    if (!bytes)
        return std::nullopt;

    WTF::Persistence::Decoder decoder(bytes->span());
    std::optional<T> value;
    decoder >> value;
    return value;
}

#if 0
ASCIILiteral SWRegistrationDatabase::statementString(StatementType type) const
{
    switch (type) {
    case StatementType::GetAllRecords:
        return "SELECT * FROM Records;"_s;
    case StatementType::InsertRecord:
        return "INSERT INTO Records VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"_s;
    case StatementType::DeleteRecord:
        return "DELETE FROM Records WHERE key = ?"_s;
    case StatementType::Invalid:
        break;
    }

    ASSERT_NOT_REACHED();
    return ""_s;
}

SQLiteStatementAutoResetScope SWRegistrationDatabase::cachedStatement(StatementType type)
{
    ASSERT(m_database);
    ASSERT(type < StatementType::Invalid);

    auto index = static_cast<uint8_t>(type);
    if (!m_cachedStatements[index]) {
        if (auto result = m_database->prepareHeapStatement(statementString(type)))
            m_cachedStatements[index] = result.value().moveToUniquePtr();
    }

    return SQLiteStatementAutoResetScope { m_cachedStatements[index].get() };
}
#endif

SWRegistrationDatabase::SWRegistrationDatabase(const String& path)
    : m_directory(path)
#if 0
    , m_cachedStatements(static_cast<size_t>(StatementType::Invalid))
#endif
{
    ASSERT(!isMainRunLoop());
    ASSERT(!m_directory.isEmpty());
}

SWRegistrationDatabase::~SWRegistrationDatabase()
{
    close();
}

void SWRegistrationDatabase::close()
{
    ASSERT(!isMainRunLoop());

#if 0
    for (size_t i = 0; i < static_cast<size_t>(StatementType::Invalid); ++i)
        m_cachedStatements[i] = nullptr;
    m_database = nullptr;
#endif
    m_scriptStorage = nullptr;
}

SWScriptStorage& SWRegistrationDatabase::scriptStorage()
{
    if (!m_scriptStorage)
        m_scriptStorage = makeUnique<SWScriptStorage>(scriptVersionDirectoryPath(m_directory));

    return *m_scriptStorage;
}

#if 0
bool SWRegistrationDatabase::prepareDatabase(ShouldCreateIfNotExists shouldCreateIfNotExists)
{
    if (m_database && m_database->isOpen())
        return true;

    if (m_directory.isEmpty())
        return false;

    auto databasePath = databaseFilePath(m_directory);
    bool databaseExists = FileSystem::fileExists(databasePath);
    if (shouldCreateIfNotExists == ShouldCreateIfNotExists::No && !databaseExists)
        return true;

    m_database = makeUnique<SQLiteDatabase>();
    FileSystem::makeAllDirectories(m_directory);
    auto openResult  = m_database->open(databasePath);
    if (!openResult) {
        auto lastError = m_database->lastError();
        if (lastError == SQLITE_CORRUPT && lastError == SQLITE_NOTADB) {
            m_database = makeUnique<SQLiteDatabase>();
            SQLiteFileSystem::deleteDatabaseFile(databasePath);
            openResult  = m_database->open(databasePath);
        }
    }

    if (!openResult) {
        RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::prepareDatabase failed to open database at '%s'", m_directory.utf8().data());
        m_database = nullptr;
        return false;
    }

    m_database->disableThreadingChecks();

    if (!ensureValidRecordsTable()) {
        m_database = nullptr;
        return false;
    }

    return true;
}

bool SWRegistrationDatabase::ensureValidRecordsTable()
{
    if (!m_database || !m_database->isOpen())
        return false;

    String statement = m_database->tableSQL("Records"_s);
    if (statement == currentRecordsTableSchema() || statement == currentRecordsTableSchemaAlternate())
        return true;

    // Table exists but statement is wrong; drop it.
    if (!statement.isEmpty()) {
        if (!m_database->executeCommand("DROP TABLE Records"_s)) {
            RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::ensureValidRecordsTable failed to drop existing table (%d) - %s", m_database->lastError(), m_database->lastErrorMsg());
            return false;
        }
    }

    // Table does not exist.
    if (!m_database->executeCommand(currentRecordsTableSchema())) {
        RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::ensureValidRecordsTable failed to create table (%d) - %s", m_database->lastError(), m_database->lastErrorMsg());
        return false;
    }

    return true;
}
#endif

std::optional<Vector<ServiceWorkerContextData>> SWRegistrationDatabase::importRegistrations()
{
#if 0
    if (!prepareDatabase(ShouldCreateIfNotExists::No))
        return std::nullopt;

    if (!m_database) {
        clearAllRegistrations();
        return Vector<ServiceWorkerContextData> { };
    }

    auto statement = cachedStatement(StatementType::GetAllRecords);
    if (!statement) {
        RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations failed on creating statement (%d) - %s", m_database->lastError(), m_database->lastErrorMsg());
        return std::nullopt;
    }

    Vector<ServiceWorkerContextData> registrations;
    int result = statement->step();
    for (; result == SQLITE_ROW; result = statement->step()) {
        auto key = ServiceWorkerRegistrationKey::fromDatabaseKey(statement->columnText(0));
        if (!key) {
            RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations failed to decode service worker registration key");
            continue;
        }
    
        auto originURL = URL { statement->columnText(1) };
        auto scopePath = statement->columnText(2);
        auto scopeURL = URL { originURL, scopePath };
        auto topOrigin = SecurityOriginData::fromDatabaseIdentifier(statement->columnText(3));
        auto lastUpdateCheckTime = WallTime::fromRawSeconds(statement->columnDouble(4));
        auto updateViaCache = convertStringToUpdateViaCache(statement->columnText(5));
        auto scriptURL = URL { statement->columnText(6) };
        auto workerType = convertStringToWorkerType(statement->columnText(7));

        std::optional<ContentSecurityPolicyResponseHeaders> contentSecurityPolicy;
        auto contentSecurityPolicyDataSpan = statement->columnBlobAsSpan(8);
        if (contentSecurityPolicyDataSpan.size()) {
            WTF::Persistence::Decoder cspDecoder(contentSecurityPolicyDataSpan);
            cspDecoder >> contentSecurityPolicy;
            if (!contentSecurityPolicy) {
                RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations failed to decode contentSecurityPolicy");
                continue;
            }
        }

        std::optional<CrossOriginEmbedderPolicy> coep;
        auto coepDataSpan = statement->columnBlobAsSpan(9);
        if (coepDataSpan.size()) {
            WTF::Persistence::Decoder coepDecoder(coepDataSpan);
            coepDecoder >> coep;
            if (!coep) {
                RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations failed to decode crossOriginEmbedderPolicy");
                continue;
            }
        }

        auto referrerPolicy = statement->columnText(10);

        MemoryCompactRobinHoodHashMap<URL, ServiceWorkerContextData::ImportedScript> scriptResourceMap;
        auto scriptResourceMapDataSpan = statement->columnBlobAsSpan(11);
        if (scriptResourceMapDataSpan.size()) {
            WTF::Persistence::Decoder scriptResourceMapDecoder(scriptResourceMapDataSpan);
            std::optional<HashMap<URL, ImportedScriptAttributes>> scriptResourceMapWithoutScripts;
            scriptResourceMapDecoder >> scriptResourceMapWithoutScripts;
            if (!scriptResourceMapWithoutScripts) {
                RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations failed to decode scriptResourceMapWithoutScripts");
                continue;
            }
            scriptResourceMap = populateScriptSourcesFromDisk(scriptStorage(), *key, WTF::move(*scriptResourceMapWithoutScripts));
        }

        auto certificateInfoDataSpan = statement->columnBlobAsSpan(12);
        std::optional<CertificateInfo> certificateInfo;
        WTF::Persistence::Decoder certificateInfoDecoder(certificateInfoDataSpan);
        certificateInfoDecoder >> certificateInfo;
        if (!certificateInfo) {
            RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations failed to decode certificateInfo");
            continue;
        }

        auto navigationPreloadStateDataSpan = statement->columnBlobAsSpan(13);
        std::optional<NavigationPreloadState> navigationPreloadState;

        WTF::Persistence::Decoder navigationPreloadStateDecoder(navigationPreloadStateDataSpan);
        navigationPreloadStateDecoder >> navigationPreloadState;
        if (!navigationPreloadState) {
            RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations failed to decode navigationPreloadState");
            continue;
        }

        // Validate the input for this registration.
        // If any part of this input is invalid, let's skip this registration.
        // FIXME: Should we return an error skipping *all* registrations?
        if (!originURL.isValid() || !topOrigin || !updateViaCache || !scriptURL.isValid() || !workerType || !scopeURL.isValid()) {
            RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations failed to decode part of the registration");
            continue;
        }
        if (key->topOrigin() != *topOrigin) {
            RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations found inconsistent registration");
            continue;
        }

        auto script = scriptStorage().retrieve(*key, scriptURL);
        if (!script) {
            RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations failed to retrieve main script for %s from disk", scriptURL.string().utf8().data());
            continue;
        }

        auto workerIdentifier = ServiceWorkerIdentifier::generate();
        auto registrationIdentifier = ServiceWorkerRegistrationIdentifier::generate();
        auto serviceWorkerData = ServiceWorkerData { workerIdentifier, registrationIdentifier, scriptURL, ServiceWorkerState::Activated, *workerType };
        auto registration = ServiceWorkerRegistrationData { WTF::move(*key), registrationIdentifier, WTF::move(scopeURL), *updateViaCache, lastUpdateCheckTime, std::nullopt, std::nullopt, WTF::move(serviceWorkerData) };
        auto contextData = ServiceWorkerContextData { std::nullopt, WTF::move(registration), workerIdentifier, WTF::move(script), WTF::move(*certificateInfo), WTF::move(*contentSecurityPolicy), WTF::move(*coep), WTF::move(referrerPolicy), WTF::move(scriptURL), *workerType, true, LastNavigationWasAppInitiated::Yes, WTF::move(scriptResourceMap), std::nullopt, WTF::move(*navigationPreloadState) };

        registrations.append(WTF::move(contextData));
    }

    if (result != SQLITE_DONE)
        RELEASE_LOG_ERROR(Storage, "SWRegistrationDatabase::importRegistrations failed on executing statement (%d) - %s", m_database->lastError(), m_database->lastErrorMsg());
#endif

    // Retrieve registrations stored via BrowserDB bridge.
    // Z_SWReg_GetAll_Dynamic returns a heap-allocated JSON array of record
    // strings with no escaping (URL/key fields are hex-encoded so '|', '"',
    // and '\' cannot corrupt framing). Pipe-separated record format:
    //   hex(key) | hex(protocolHostAndPort) | hex(scopePath) | hex(scriptURL)
    //   | workerType | updateViaCache | lastUpdateCheckTime
    //   | hex(referrerPolicy) | hex(contentSecurityPolicy)
    //   | hex(crossOriginEmbedderPolicy) | hex(certificateInfo)
    //   | hex(navigationPreloadState)
    //   | hex(scriptResourceMap without sources) | hex(routes)
    // Legacy unencoded URL/key fields are accepted on read for compatibility.
    // Records written before the extended format have only the first five
    // fields; missing fields fall back to defaults.
    Vector<ServiceWorkerContextData> registrations;
    {
        uint8_t* bridgeBuf = nullptr;
        size_t bridgeLen = 0;
        int bridgeResult = ZSWRegBridge::getAllDynamic(&bridgeBuf, &bridgeLen);
        if (bridgeResult != 0) {
            if (bridgeBuf)
                ZSWRegBridge::freeBuffer(bridgeBuf, bridgeLen);
            RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations: BrowserDB bridge getAllDynamic failed (%d)", bridgeResult);
            return std::nullopt;
        }

        String bridgeString;
        if (bridgeBuf && bridgeLen)
            bridgeString = String::fromUTF8(std::span<const char> { reinterpret_cast<const char*>(bridgeBuf), bridgeLen });
        else
            bridgeString = "[]"_s;
        if (bridgeBuf)
            ZSWRegBridge::freeBuffer(bridgeBuf, bridgeLen);

        if (bridgeString.isNull()) {
            RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations: BrowserDB bridge data is not valid UTF-8");
            return std::nullopt;
        }

        // Extract the quoted record strings from the JSON array.
        Vector<String> recordStrings;
        {
            bool inQuotes = false;
            std::optional<size_t> recordStart;
            for (size_t i = 0; i < bridgeString.length(); ++i) {
                if (bridgeString[i] != '"')
                    continue;
                inQuotes = !inQuotes;
                if (inQuotes)
                    recordStart = i + 1;
                else if (recordStart) {
                    recordStrings.append(bridgeString.substring(*recordStart, i - *recordStart));
                    recordStart = std::nullopt;
                }
            }
        }

        for (auto& recordString : recordStrings) {
            Vector<String> fields;
            size_t fieldStart = 0;
            while (true) {
                auto separator = recordString.find('|', fieldStart);
                if (separator == notFound) {
                    fields.append(recordString.substring(fieldStart));
                    break;
                }
                fields.append(recordString.substring(fieldStart, separator - fieldStart));
                fieldStart = separator + 1;
            }
            if (fields.size() < 5) {
                RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations: malformed registration record '%s'", recordString.utf8().data());
                continue;
            }

            auto decodeField = [](const String& field) -> String {
                if (auto decoded = hexDecodeUTF8(field))
                    return *decoded;
                return field;
            };

            auto keyField = decodeField(fields[0]);
            auto key = ServiceWorkerRegistrationKey::fromDatabaseKey(keyField);
            if (!key) {
                RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations: failed to decode registration key '%s'", keyField.utf8().data());
                continue;
            }

            auto originURL = URL { decodeField(fields[1]) };
            auto scopeURL = URL { originURL, decodeField(fields[2]) };
            auto scriptURL = URL { decodeField(fields[3]) };
            auto workerTypeValue = parseInteger<int>(StringView { fields[4] });
            if (!originURL.isValid() || !scopeURL.isValid() || !scriptURL.isValid() || !workerTypeValue || (*workerTypeValue != 0 && *workerTypeValue != 1)) {
                RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations: invalid registration record '%s'", recordString.utf8().data());
                continue;
            }
            auto workerType = static_cast<WorkerType>(*workerTypeValue);

            if (key->scope() != scopeURL) {
                RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations: inconsistent registration scope in record '%s'", recordString.utf8().data());
                continue;
            }

            auto updateViaCache = ServiceWorkerUpdateViaCache::Imports;
            auto lastUpdateCheckTime = WallTime::now();
            String referrerPolicy;
            ContentSecurityPolicyResponseHeaders contentSecurityPolicy;
            CrossOriginEmbedderPolicy crossOriginEmbedderPolicy;
            CertificateInfo certificateInfo;
            auto navigationPreloadState = NavigationPreloadState::defaultValue();
            HashMap<URL, ImportedScriptAttributes> scriptResourceMapWithoutScripts;
            Vector<ServiceWorkerRoute> routes;

            if (fields.size() > 5) {
                if (auto value = parseInteger<int>(StringView { fields[5] }); value && *value >= 0 && *value <= static_cast<int>(ServiceWorkerUpdateViaCache::None))
                    updateViaCache = static_cast<ServiceWorkerUpdateViaCache>(*value);
            }
            if (fields.size() > 6) {
                size_t parsedLength = 0;
                double value = parseDouble(StringView { fields[6] }, parsedLength);
                if (parsedLength == fields[6].length() && value > 0)
                    lastUpdateCheckTime = WallTime::fromSecondsSinceEpoch(Seconds { value });
            }
            if (fields.size() > 7) {
                auto decoded = decodePersistenceHex<String>(fields[7]);
                if (!decoded) {
                    RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations: failed to decode referrerPolicy");
                    continue;
                }
                referrerPolicy = WTF::move(*decoded);
            }
            if (fields.size() > 8) {
                auto decoded = decodePersistenceHex<ContentSecurityPolicyResponseHeaders>(fields[8]);
                if (!decoded) {
                    RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations: failed to decode contentSecurityPolicy");
                    continue;
                }
                contentSecurityPolicy = WTF::move(*decoded);
            }
            if (fields.size() > 9) {
                auto decoded = decodePersistenceHex<CrossOriginEmbedderPolicy>(fields[9]);
                if (!decoded) {
                    RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations: failed to decode crossOriginEmbedderPolicy");
                    continue;
                }
                crossOriginEmbedderPolicy = WTF::move(*decoded);
            }
            if (fields.size() > 10) {
                auto decoded = decodePersistenceHex<CertificateInfo>(fields[10]);
                if (!decoded) {
                    RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations: failed to decode certificateInfo");
                    continue;
                }
                certificateInfo = WTF::move(*decoded);
            }
            if (fields.size() > 11) {
                auto decoded = decodePersistenceHex<NavigationPreloadState>(fields[11]);
                if (!decoded) {
                    RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations: failed to decode navigationPreloadState");
                    continue;
                }
                navigationPreloadState = WTF::move(*decoded);
            }
            if (fields.size() > 12) {
                auto decoded = decodePersistenceHex<HashMap<URL, ImportedScriptAttributes>>(fields[12]);
                if (!decoded) {
                    RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations: failed to decode scriptResourceMap");
                    continue;
                }
                scriptResourceMapWithoutScripts = WTF::move(*decoded);
            }
            if (fields.size() > 13) {
                auto decoded = decodePersistenceHex<Vector<ServiceWorkerRoute>>(fields[13]);
                if (!decoded) {
                    RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations: failed to decode routes");
                    continue;
                }
                routes = WTF::move(*decoded);
            }

            auto script = scriptStorage().retrieve(*key, scriptURL);
            if (!script) {
                RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::importRegistrations: failed to retrieve main script for %s from disk", scriptURL.string().utf8().data());
                continue;
            }

            auto scriptResourceMap = populateScriptSourcesFromDisk(scriptStorage(), *key, WTF::move(scriptResourceMapWithoutScripts));

            auto workerIdentifier = ServiceWorkerIdentifier::generate();
            auto registrationIdentifier = ServiceWorkerRegistrationIdentifier::generate();
            auto serviceWorkerData = ServiceWorkerData { workerIdentifier, registrationIdentifier, scriptURL, ServiceWorkerState::Activated, workerType };
            auto registration = ServiceWorkerRegistrationData { WTF::move(*key), registrationIdentifier, WTF::move(scopeURL), updateViaCache, lastUpdateCheckTime, std::nullopt, std::nullopt, WTF::move(serviceWorkerData) };
            auto contextData = ServiceWorkerContextData { std::nullopt, WTF::move(registration), workerIdentifier, WTF::move(script), WTF::move(certificateInfo), WTF::move(contentSecurityPolicy), WTF::move(crossOriginEmbedderPolicy), WTF::move(referrerPolicy), WTF::move(scriptURL), workerType, true, LastNavigationWasAppInitiated::Yes, WTF::move(scriptResourceMap), std::nullopt, WTF::move(navigationPreloadState), WTF::move(routes) };

            registrations.append(WTF::move(contextData));
        }
    }

    RELEASE_LOG(ServiceWorker, "SWRegistrationDatabase::importRegistrations: imported %zu registrations from BrowserDB bridge", registrations.size());
    return registrations;
}

std::optional<Vector<ServiceWorkerScripts>> SWRegistrationDatabase::updateRegistrations(const Vector<ServiceWorkerContextData>& registrationsToUpdate, const Vector<ServiceWorkerRegistrationKey>& registrationsToDelete)
{
#if 0
    if (!prepareDatabase(ShouldCreateIfNotExists::Yes))
        return std::nullopt;

    SQLiteTransaction transaction(*m_database);
    transaction.begin();

    for (auto& registration : registrationsToDelete) {
        auto statement = cachedStatement(StatementType::DeleteRecord);
        if (!statement || !statement->bindText(1, registration.toDatabaseKey()) || statement->step() != SQLITE_DONE) {
            RELEASE_LOG_ERROR(Storage, "SWRegistrationDatabase::updateRegistrations failed to delete record (%d) - %s", m_database->lastError(), m_database->lastErrorMsg());
            return std::nullopt;
        }
        scriptStorage().clear(registration);
#endif

    // Delete registrations via BrowserDB bridge (keyed by toDatabaseKey())
    for (auto& registration : registrationsToDelete) {
        auto dbKeyStr = registration.toDatabaseKey().utf8();
        ZSWRegBridge::deleteRegistration(reinterpret_cast<const uint8_t*>(dbKeyStr.data()), dbKeyStr.length());
        scriptStorage().clear(registration);
    }

#if 0
    for (auto&& data : registrationsToUpdate) {
        auto statement = cachedStatement(StatementType::InsertRecord);
        if (!statement) {
            RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::updateRegistrations failed to prepare statement for inserting record (%d) - %s", m_database->lastError(), m_database->lastErrorMsg());
            return std::nullopt;
        }

        WTF::Persistence::Encoder cspEncoder;
        cspEncoder << data.contentSecurityPolicy;
        WTF::Persistence::Encoder coepEncoder;
        coepEncoder << data.crossOriginEmbedderPolicy;
        WTF::Persistence::Encoder scriptResourceMapEncoder;
        scriptResourceMapEncoder << stripScriptSources(data.scriptResourceMap);
        WTF::Persistence::Encoder certificateInfoEncoder;
        certificateInfoEncoder << data.certificateInfo;
        WTF::Persistence::Encoder navigationPreloadStateEncoder;
        navigationPreloadStateEncoder << data.navigationPreloadState;

        if (statement->bindText(1, data.registration.key.toDatabaseKey()) != SQLITE_OK
            || statement->bindText(2, data.registration.scopeURL.protocolHostAndPort()) != SQLITE_OK
            || statement->bindText(3, data.registration.scopeURL.path().toString()) != SQLITE_OK
            || statement->bindText(4, data.registration.key.topOrigin().databaseIdentifier()) != SQLITE_OK
            || statement->bindDouble(5, data.registration.lastUpdateTime.secondsSinceEpoch().value()) != SQLITE_OK
            || statement->bindText(6, StringView { convertUpdateViaCacheToString(data.registration.updateViaCache) }) != SQLITE_OK
            || statement->bindText(7, data.scriptURL.string()) != SQLITE_OK
            || statement->bindText(8, StringView { convertWorkerTypeToString(data.workerType) }) != SQLITE_OK
            || statement->bindBlob(9, std::span(cspEncoder.buffer(), cspEncoder.bufferSize())) != SQLITE_OK
            || statement->bindBlob(10, std::span(coepEncoder.buffer(), coepEncoder.bufferSize())) != SQLITE_OK
            || statement->bindText(11, data.referrerPolicy) != SQLITE_OK
            || statement->bindBlob(12, std::span(scriptResourceMapEncoder.buffer(), scriptResourceMapEncoder.bufferSize())) != SQLITE_OK
            || statement->bindBlob(13, std::span(certificateInfoEncoder.buffer(), certificateInfoEncoder.bufferSize())) != SQLITE_OK
            || statement->bindBlob(14, std::span(navigationPreloadStateEncoder.buffer(), navigationPreloadStateEncoder.bufferSize())) != SQLITE_OK
            || statement->step() != SQLITE_DONE) {
            RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::updateRegistrations failed to insert record (%i) - %s", m_database->lastError(), m_database->lastErrorMsg());
            return std::nullopt;
        }
    }
    
    transaction.commit();
    RELEASE_LOG(ServiceWorker, "SWRegistrationDatabase::updateRegistrations added/updated %zu registrations and removed %zu registrations", registrationsToUpdate.size(), registrationsToDelete.size());
#endif

    // Store registrations via BrowserDB bridge. Pipe-separated record format;
    // URL/key fields are hex-encoded UTF-8 and fields after workerType are
    // hex-encoded Persistence blobs (see importRegistrations() for full layout).
    for (auto&& data : registrationsToUpdate) {
        auto dbKeyStr = data.registration.key.toDatabaseKey().utf8();
        StringBuilder storeBuilder;
        storeBuilder.append(hexEncodeUTF8(data.registration.key.toDatabaseKey()));
        storeBuilder.append('|');
        storeBuilder.append(hexEncodeUTF8(data.registration.scopeURL.protocolHostAndPort()));
        storeBuilder.append('|');
        storeBuilder.append(hexEncodeUTF8(data.registration.scopeURL.path().toString()));
        storeBuilder.append('|');
        storeBuilder.append(hexEncodeUTF8(data.scriptURL.string()));
        storeBuilder.append('|');
        storeBuilder.append(String::number(static_cast<int>(data.workerType)));
        storeBuilder.append('|');
        storeBuilder.append(String::number(static_cast<int>(data.registration.updateViaCache)));
        storeBuilder.append('|');
        storeBuilder.append(String::number(data.registration.lastUpdateTime.secondsSinceEpoch().value()));
        storeBuilder.append('|');
        storeBuilder.append(encodePersistenceHex(data.referrerPolicy));
        storeBuilder.append('|');
        storeBuilder.append(encodePersistenceHex(data.contentSecurityPolicy));
        storeBuilder.append('|');
        storeBuilder.append(encodePersistenceHex(data.crossOriginEmbedderPolicy));
        storeBuilder.append('|');
        storeBuilder.append(encodePersistenceHex(data.certificateInfo));
        storeBuilder.append('|');
        storeBuilder.append(encodePersistenceHex(data.navigationPreloadState));
        storeBuilder.append('|');
        storeBuilder.append(encodePersistenceHex(stripScriptSources(data.scriptResourceMap)));
        storeBuilder.append('|');
        storeBuilder.append(encodePersistenceHex(data.routes));
        auto storeData = storeBuilder.toString().utf8();
        int storeResult = ZSWRegBridge::storeRegistration(
            reinterpret_cast<const uint8_t*>(dbKeyStr.data()), dbKeyStr.length(),
            reinterpret_cast<const uint8_t*>(storeData.data()), storeData.length());
        if (storeResult != 0) {
            RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::updateRegistrations: BrowserDB bridge storeRegistration failed (%d)", storeResult);
            return std::nullopt;
        }
    }

    for (auto& registrationKey : registrationsToDelete)
        scriptStorage().clear(registrationKey);

    Vector<ServiceWorkerScripts> result;
    for (auto& data : registrationsToUpdate) {
        auto mainScript = scriptStorage().store(data.registration.key, data.scriptURL, data.script);
        if (!mainScript)
            continue;
        MemoryCompactRobinHoodHashMap<URL, ScriptBuffer> importedScripts;

        for (auto& [scriptURL, script] : data.scriptResourceMap) {
            auto importedScript = scriptStorage().store(data.registration.key, scriptURL, script.script);
            if (importedScript)
                importedScripts.add(scriptURL, importedScript);
        }
        result.append(ServiceWorkerScripts { data.serviceWorkerIdentifier, WTF::move(mainScript), WTF::move(importedScripts) });
    }

    return result;
}

std::optional<Vector<ServiceWorkerContextData>> SWRegistrationDatabase::importRegistrations(const SecurityOriginData& topOrigin)
{
    auto allRegistrations = importRegistrations();
    if (!allRegistrations)
        return std::nullopt;

    Vector<ServiceWorkerContextData> filtered;
    for (auto& contextData : *allRegistrations) {
        if (contextData.registration.key.topOrigin() == topOrigin)
            filtered.append(WTF::move(contextData));
    }
    return filtered;
}

std::optional<HashSet<ClientOrigin>> SWRegistrationDatabase::importOrigins()
{
    auto allRegistrations = importRegistrations();
    if (!allRegistrations)
        return std::nullopt;

    HashSet<ClientOrigin> origins;
    for (auto& contextData : *allRegistrations)
        origins.add(ClientOrigin { contextData.registration.key.topOrigin(), SecurityOriginData::fromURL(contextData.registration.scopeURL) });
    return origins;
}

std::optional<ServiceWorkerScripts> SWRegistrationDatabase::retrieveWorkerScripts(ServiceWorkerIdentifier identifier, const ServiceWorkerRegistrationKey& registrationKey, const URL& mainScriptURL, const Vector<URL>& importedScriptURLs)
{
    auto mainScript = scriptStorage().retrieve(registrationKey, mainScriptURL);
    if (!mainScript) {
        RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::retrieveWorkerScripts failed to retrieve main script from disk for service worker %" PRIu64, identifier.toUInt64());
        return std::nullopt;
    }

    MemoryCompactRobinHoodHashMap<URL, ScriptBuffer> importedScripts;
    for (auto& url : importedScriptURLs) {
        auto script = scriptStorage().retrieve(registrationKey, url);
        if (!script) {
            RELEASE_LOG_ERROR(ServiceWorker, "SWRegistrationDatabase::retrieveWorkerScripts failed to retrieve imported script from disk for service worker %" PRIu64, identifier.toUInt64());
            return std::nullopt;
        }
        importedScripts.add(url, WTF::move(script));
    }
    return ServiceWorkerScripts { identifier, WTF::move(mainScript), WTF::move(importedScripts) };
}

void SWRegistrationDatabase::deleteAllFiles()
{
    close();
    FileSystem::deleteNonEmptyDirectory(scriptDirectoryPath(m_directory));
    FileSystem::deleteEmptyDirectory(m_directory);
    ZSWRegBridge::deleteAll();
}

void SWRegistrationDatabase::clearAllRegistrations()
{
    deleteAllFiles();
}

} // namespace WebCore
