/*
 * Copyright (C) 2020 Igalia S.L.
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
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS ``AS IS''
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
#include "GPUProcessMain.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <unistd.h>

#if ENABLE(GPU_PROCESS) && (PLATFORM(GTK) || PLATFORM(WPE))
#include "AuxiliaryProcessMain.h"
#include "GPUProcess.h"
#endif

namespace WebKit {

#if ENABLE(GPU_PROCESS) && (PLATFORM(GTK) || PLATFORM(WPE))
class GPUProcessMainGLib final: public AuxiliaryProcessMainBase<GPUProcess> {
public:
    bool platformInitialize() override
    {
        return true;
    }
};
#endif

extern "C" int hajr_seal_process(unsigned int process_type);
extern "C" int Z_Init_Subsystems(const char* profile_path);
extern "C" void hajr_trace_set_process_kind(uint8_t);

#define HAJR_GPU_PROCESS 2

int GPUProcessMain(int argc, char** argv)
{
    hajr_trace_set_process_kind(4);
    if (int rc = hajr_seal_process(HAJR_GPU_PROCESS); rc != 0) {
        fprintf(stderr, "[HAJR] FATAL: hajr_seal_process(GPU) failed (rc=%d), aborting\n", rc);
        _exit(1);
    }
    // Resolve profile directory via ZAWRA_PROFILE_DIR / ZAWRA_PROFILE / $HOME/.zawra/profile (fallback /tmp/zawra-profile)
    if (int rc = Z_Init_Subsystems(nullptr); rc != 0)
        fprintf(stderr, "[ZAWRA] ERROR: Z_Init_Subsystems(GPU) failed (rc=%d)\n", rc);
#if ENABLE(GPU_PROCESS) && (PLATFORM(GTK) || PLATFORM(WPE))
    return AuxiliaryProcessMain<GPUProcessMainGLib>(argc, argv);
#else
    return 0;
#endif
}

} // namespace WebKit
