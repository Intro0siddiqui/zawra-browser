/*
 * Copyright (C) 2019 Igalia S.L.
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Library General Public
 * License as published by the Free Software Foundation; either
 * version 2 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Library General Public License for more details.
 *
 * You should have received a copy of the GNU Library General Public License
 * along with this library; see the file COPYING.LIB.  If not, write to
 * the Free Software Foundation, Inc., 51 Franklin Street, Fifth Floor,
 * Boston, MA 02110-1301, USA.
 */

// Zawra: In-memory IconDatabase (SQLite removed; N/A in Zawra).

#include "config.h"
#include "IconDatabase.h"

#include <WebCore/BitmapImage.h>
#include <WebCore/NativeImage.h>
#include <WebCore/SharedBuffer.h>
#include <wtf/RunLoop.h>

namespace WebKit {
using namespace WebCore;

IconDatabase::IconDatabase(const String&, AllowDatabaseWrite allowDatabaseWrite)
    : m_workQueue(WorkQueue::create("org.webkit.IconDatabase"_s))
    , m_allowDatabaseWrite(allowDatabaseWrite)
{
}

IconDatabase::~IconDatabase() = default;

void IconDatabase::invalidate()
{
    Locker locker { m_lock };
    m_invalidated = true;
}

void IconDatabase::checkIconURLAndSetPageURLIfNeeded(const String& iconURL, const String& pageURL, AllowDatabaseWrite, CompletionHandler<void(bool, bool)>&& completionHandler)
{
    ASSERT(isMainRunLoop());

    bool result = false;
    bool changed = false;

    if (!iconURL.isEmpty() && !pageURL.isEmpty()) {
        Locker locker { m_lock };
        if (!m_invalidated) {
            auto existingURLs = m_pageURLToIconURLMap.get(pageURL);
            if (existingURLs.contains(iconURL)) {
                result = true;
            } else if (m_iconDataMap.contains(iconURL)) {
                auto addResult = m_pageURLToIconURLMap.ensure(pageURL, [] {
                    return ListHashSet<String> { };
                });
                addResult.iterator->value.add(iconURL);
                result = true;
                changed = true;
            }
        }
    }

    RunLoop::mainSingleton().dispatch([result, changed, completionHandler = WTF::move(completionHandler), protectedThis = protect(*this)]() mutable {
        completionHandler(result, changed);
    });
}

void IconDatabase::loadIconsForPageURL(const String& pageURL, AllowDatabaseWrite, CompletionHandler<void(Vector<WebCore::PlatformImagePtr>&&)>&& completionHandler)
{
    ASSERT(isMainRunLoop());

    Vector<Vector<uint8_t>> iconBytesList;
    if (!pageURL.isEmpty()) {
        Locker locker { m_lock };
        if (!m_invalidated) {
            auto iconURLs = m_pageURLToIconURLMap.get(pageURL);
            iconBytesList.reserveInitialCapacity(iconURLs.size());
            for (const auto& iconURL : iconURLs) {
                auto it = m_iconDataMap.find(iconURL);
                if (it != m_iconDataMap.end() && !it->value.isEmpty())
                    iconBytesList.append(it->value);
            }
        }
    }

    RunLoop::mainSingleton().dispatch([iconBytesList = WTF::move(iconBytesList), completionHandler = WTF::move(completionHandler), protectedThis = protect(*this)]() mutable {
        Vector<WebCore::PlatformImagePtr> icons;
        icons.reserveInitialCapacity(iconBytesList.size());
        for (auto& encodedBytes : iconBytesList) {
            if (encodedBytes.isEmpty())
                continue;
            RefPtr bitmapImage = BitmapImage::create();
            bitmapImage->setData(SharedBuffer::create(WTF::move(encodedBytes)), true);
            if (RefPtr nativeImage = bitmapImage->currentNativeImage())
                icons.append(nativeImage->platformImage());
        }
        completionHandler(WTF::move(icons));
    });
}

ListHashSet<String> IconDatabase::iconURLsForPageURL(const String& pageURL)
{
    ASSERT(isMainRunLoop());

    Locker locker { m_lock };
    if (m_invalidated || pageURL.isEmpty())
        return { };
    return m_pageURLToIconURLMap.get(pageURL);
}

void IconDatabase::setIconForPageURL(const String& iconURL, std::span<const uint8_t> iconData, const String& pageURL, AllowDatabaseWrite, CompletionHandler<void(bool)>&& completionHandler)
{
    ASSERT(isMainRunLoop());

    bool result = false;
    if (!iconURL.isEmpty() && !pageURL.isEmpty()) {
        Locker locker { m_lock };
        if (!m_invalidated) {
            if (!iconData.empty())
                m_iconDataMap.set(iconURL, Vector<uint8_t>(iconData));

            if (m_iconDataMap.contains(iconURL)) {
                auto addResult = m_pageURLToIconURLMap.ensure(pageURL, [] {
                    return ListHashSet<String> { };
                });
                addResult.iterator->value.add(iconURL);
                result = true;
            }
        }
    }

    RunLoop::mainSingleton().dispatch([result, completionHandler = WTF::move(completionHandler), protectedThis = protect(*this)]() mutable {
        completionHandler(result);
    });
}

void IconDatabase::clear(CompletionHandler<void()>&& completionHandler)
{
    ASSERT(isMainRunLoop());

    {
        Locker locker { m_lock };
        m_pageURLToIconURLMap.clear();
        m_iconDataMap.clear();
    }

    RunLoop::mainSingleton().dispatch([completionHandler = WTF::move(completionHandler), protectedThis = protect(*this)]() mutable {
        completionHandler();
    });
}

} // namespace WebKit
