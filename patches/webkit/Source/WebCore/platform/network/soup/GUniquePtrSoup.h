/*
 * Copyright (C) 2014 Igalia S.L.
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Library General Public
 * License as published by the Free Software Foundation; either
 * version 2 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public License
 * along with this library; see the file COPYING.LIB.  If not, write to
 * the Free Software Foundation, Inc., 51 Franklin Street, Fifth Floor,
 * Boston, MA 02110-1301, USA.
 */

#pragma once

// Zawra: libsoup was removed, so the SoupCookie/SoupHSTSPolicy/
// SoupMessageHeaders unique-pointer deleters that used to live here are
// gone. Cookies are WebCore::Cookie values, headers are HTTPHeaderMap,
// and HSTS policies are plain structs owned by ZawraNetworkSession.
// This header is retained because upstream sources include it under
// USE(SOUP) (some rely on it transitively including GUniquePtr.h);
// new code should not rely on it for soup types.
#include <wtf/glib/GUniquePtr.h>
