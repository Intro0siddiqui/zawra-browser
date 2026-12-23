/*
 * Copyright (C) 2010 Apple Inc. All rights reserved.
 * Portions Copyright (c) 2010 Motorola Mobility, Inc. All rights reserved.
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
 * THIS SOFTWARE IS PROVIDED BY MOTOROLA INC. AND ITS CONTRIBUTORS ``AS IS''
 * AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
 * THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
 * PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL MOTOROLA INC. OR ITS CONTRIBUTORS
 * BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
 * CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
 * SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
 * INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
 * CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
 * ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF
 * THE POSSIBILITY OF SUCH DAMAGE.
 */

#include "config.h"
#include "ProcessExecutablePath.h"

#include <glib.h>
#include <wtf/FileSystem.h>

namespace WebKit {

static String findWebKitProcess(const ASCIILiteral processName)
{
    const char* execDirectory = g_getenv("WEBKIT_EXEC_PATH");
    if (execDirectory) {
        String processPath = FileSystem::pathByAppendingComponent(FileSystem::stringFromFileSystemRepresentation(execDirectory), processName);
        if (FileSystem::fileExists(processPath))
            return processPath;
        g_warning("WEBKIT_EXEC_PATH is set to '%s', but auxiliary process '%s' was not found there", execDirectory, processName.characters());
    }

    CString currentExec = FileSystem::currentExecutablePath();
    if (!currentExec.isNull()) {
        String currentDir = FileSystem::parentPath(FileSystem::stringFromFileSystemRepresentation(currentExec.data()));
        String processPath = FileSystem::pathByAppendingComponent(currentDir, processName);
        if (FileSystem::fileExists(processPath))
            return processPath;
    }

    String fallbackPath = FileSystem::pathByAppendingComponent(FileSystem::stringFromFileSystemRepresentation(PKGLIBEXECDIR), processName);
    if (!FileSystem::fileExists(fallbackPath))
        g_warning("Auxiliary process '%s' not found in WEBKIT_EXEC_PATH, executable directory, or PKGLIBEXECDIR ('%s')", processName.characters(), PKGLIBEXECDIR);
    return fallbackPath;
}

String executablePathOfWebProcess()
{
#if PLATFORM(WPE)
    return findWebKitProcess("WPEWebProcess"_s);
#else
    return findWebKitProcess("WebKitWebProcess"_s);
#endif
}

String executablePathOfNetworkProcess()
{
#if PLATFORM(WPE)
    return findWebKitProcess("WPENetworkProcess"_s);
#else
    return findWebKitProcess("WebKitNetworkProcess"_s);
#endif
}

#if ENABLE(GPU_PROCESS)
String executablePathOfGPUProcess()
{
#if PLATFORM(WPE)
    return findWebKitProcess("WPEGPUProcess"_s);
#else
    return findWebKitProcess("WebKitGPUProcess"_s);
#endif
}
#endif

} // namespace WebKit
