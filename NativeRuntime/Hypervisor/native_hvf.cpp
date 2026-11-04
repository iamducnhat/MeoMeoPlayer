// MeoMeoPlayer native Hypervisor.framework bring-up selftest.
//
// This is intentionally a small bare-metal experiment, not an Android VM.
// It owns the guest RAM and payload, handles one PL011-style MMIO UART trap,
// and uses HVC as the explicit guest completion boundary.  Keeping this
// boundary small makes the result useful when the Android runtime is migrated
// away from the SDK emulator in a later milestone.

#include <Hypervisor/Hypervisor.h>

#include <atomic>
#include <chrono>
#include <cstdlib>
#include <cstdint>
#include <cstring>
#include <fstream>
#include <filesystem>
#include <iomanip>
#include <iostream>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

namespace {

constexpr std::size_t kGuestRamSize = 16u * 1024u * 1024u;
constexpr uint64_t kGuestRamIPA = 0;
constexpr uint64_t kGuestEntryIPA = 0;
constexpr uint64_t kUARTBase = 0x10000000ull;
constexpr uint64_t kSentinelIPA = 0x2000ull;
constexpr uint64_t kSentinelValue = 0x4d4f4d45454f504cull;
constexpr uint32_t kDefaultTimeoutMS = 2000;

struct Options {
    std::string payloadPath = ".build/native-hvf/guest_payload.bin";
    std::string reportPath = ".build/native-hvf/native-hvf-report.json";
    uint32_t timeoutMS = kDefaultTimeoutMS;
};

struct HVFailure {
    std::string operation;
    hv_return_t code = HV_SUCCESS;
};

struct ExceptionRecord {
    uint32_t exitNumber = 0;
    hv_exit_reason_t reason = HV_EXIT_REASON_UNKNOWN;
    uint64_t syndrome = 0;
    uint64_t virtualAddress = 0;
    uint64_t physicalAddress = 0;
    uint64_t pc = 0;
};

struct TestResult {
    bool passed = false;
    bool vmCreated = false;
    bool memoryMapped = false;
    bool vcpuCreated = false;
    bool guestHVC = false;
    bool watchdogFired = false;
    bool sentinelVerified = false;
    bool uartVerified = false;
    bool cleanedUp = false;
    uint64_t guestRAMIPA = kGuestRamIPA;
    uint64_t guestRAMSize = kGuestRamSize;
    uintptr_t hostRAMAddress = 0;
    uint64_t guestEntryIPA = kGuestEntryIPA;
    uint64_t sentinelIPA = kSentinelIPA;
    uint64_t sentinelExpected = kSentinelValue;
    uint64_t sentinelObserved = 0;
    uint64_t vcpuID = 0;
    uint64_t vcpuExitCount = 0;
    uint64_t mmioTrapCount = 0;
    uint64_t elapsedMS = 0;
    std::string guestOutput;
    std::string failure;
    std::vector<HVFailure> hvFailures;
    std::vector<ExceptionRecord> exceptions;
};

std::string hex(uint64_t value) {
    std::ostringstream stream;
    stream << "0x" << std::hex << std::setfill('0') << std::setw(16) << value;
    return stream.str();
}

std::string jsonEscape(const std::string &value) {
    std::ostringstream stream;
    for (unsigned char ch : value) {
        switch (ch) {
            case '"': stream << "\\\""; break;
            case '\\': stream << "\\\\"; break;
            case '\n': stream << "\\n"; break;
            case '\r': stream << "\\r"; break;
            case '\t': stream << "\\t"; break;
            default:
                if (ch < 0x20) {
                    stream << "\\u" << std::hex << std::setfill('0') << std::setw(4)
                           << static_cast<unsigned int>(ch);
                } else {
                    stream << static_cast<char>(ch);
                }
        }
    }
    return stream.str();
}

void recordFailure(TestResult &result, const char *operation, hv_return_t code) {
    result.hvFailures.push_back({operation, code});
}

bool parseUInt(const char *text, uint32_t &value) {
    if (text == nullptr || *text == '\0') return false;
    char *end = nullptr;
    unsigned long parsed = std::strtoul(text, &end, 10);
    if (end == nullptr || *end != '\0' || parsed > UINT32_MAX) return false;
    value = static_cast<uint32_t>(parsed);
    return true;
}

bool parseOptions(int argc, char **argv, Options &options, std::string &error) {
    for (int index = 1; index < argc; ++index) {
        const std::string argument(argv[index]);
        auto nextValue = [&](const char *flag, std::string &target) -> bool {
            if (argument != flag) return false;
            if (index + 1 >= argc) {
                error = std::string(flag) + " requires a value";
                return true;
            }
            target = argv[++index];
            return true;
        };
        if (nextValue("--payload", options.payloadPath) ||
            nextValue("--report", options.reportPath)) {
            if (!error.empty()) return false;
            continue;
        }
        if (argument == "--timeout-ms") {
            if (index + 1 >= argc || !parseUInt(argv[++index], options.timeoutMS) ||
                options.timeoutMS == 0 || options.timeoutMS > 60000) {
                error = "--timeout-ms must be between 1 and 60000";
                return false;
            }
            continue;
        }
        if (argument == "--help" || argument == "-h") {
            std::cout << "Usage: native-hvf-selftest [--payload FILE] [--report FILE] [--timeout-ms N]\n";
            std::exit(0);
        }
        error = "unknown argument: " + argument;
        return false;
    }
    return true;
}

bool readPayload(const std::string &path, std::vector<uint8_t> &payload, std::string &error) {
    std::ifstream input(path, std::ios::binary);
    if (!input) {
        error = "cannot open guest payload: " + path;
        return false;
    }
    input.seekg(0, std::ios::end);
    const std::streamoff length = input.tellg();
    input.seekg(0, std::ios::beg);
    if (length <= 0 || static_cast<uint64_t>(length) > kSentinelIPA ||
        static_cast<uint64_t>(length) > kGuestRamSize ||
        (static_cast<uint64_t>(length) & 3u) != 0) {
        error = "payload must be non-empty, 4-byte aligned, and end before the sentinel";
        return false;
    }
    payload.resize(static_cast<std::size_t>(length));
    input.read(reinterpret_cast<char *>(payload.data()), length);
    if (!input) {
        error = "short read of guest payload: " + path;
        return false;
    }
    return true;
}

void writeReport(const std::string &path, const TestResult &result) {
    const std::filesystem::path reportPath(path);
    if (!reportPath.parent_path().empty()) {
        std::error_code error;
        std::filesystem::create_directories(reportPath.parent_path(), error);
    }
    std::ofstream output(path, std::ios::trunc);
    if (!output) return;
    output << "{\n"
           << "  \"schema\": \"meomeoplayer.native-hvf-selftest.v1\",\n"
           << "  \"scope\": \"bare-metal ARM64 Hypervisor.framework selftest; not Android\",\n"
           << "  \"status\": \"" << (result.passed ? "passed" : "failed") << "\",\n"
           << "  \"host_arch\": \"arm64\",\n"
           << "  \"vm_created\": " << (result.vmCreated ? "true" : "false") << ",\n"
           << "  \"memory_mapped\": " << (result.memoryMapped ? "true" : "false") << ",\n"
           << "  \"guest_ram_ipa\": \"" << hex(result.guestRAMIPA) << "\",\n"
           << "  \"guest_ram_size\": " << result.guestRAMSize << ",\n"
           << "  \"host_ram_address\": \"" << hex(result.hostRAMAddress) << "\",\n"
           << "  \"guest_entry_ipa\": \"" << hex(result.guestEntryIPA) << "\",\n"
           << "  \"sentinel_ipa\": \"" << hex(result.sentinelIPA) << "\",\n"
           << "  \"sentinel_expected\": \"" << hex(result.sentinelExpected) << "\",\n"
           << "  \"sentinel_observed\": \"" << hex(result.sentinelObserved) << "\",\n"
           << "  \"sentinel_verified\": " << (result.sentinelVerified ? "true" : "false") << ",\n"
           << "  \"vcpu_created\": " << (result.vcpuCreated ? "true" : "false") << ",\n"
           << "  \"vcpu_id\": \"" << hex(result.vcpuID) << "\",\n"
           << "  \"vcpu_exit_count\": " << result.vcpuExitCount << ",\n"
           << "  \"mmio_trap_count\": " << result.mmioTrapCount << ",\n"
           << "  \"guest_hvc\": " << (result.guestHVC ? "true" : "false") << ",\n"
           << "  \"watchdog_fired\": " << (result.watchdogFired ? "true" : "false") << ",\n"
           << "  \"uart_output\": \"" << jsonEscape(result.guestOutput) << "\",\n"
           << "  \"uart_verified\": " << (result.uartVerified ? "true" : "false") << ",\n"
           << "  \"elapsed_ms\": " << result.elapsedMS << ",\n"
           << "  \"cleaned_up\": " << (result.cleanedUp ? "true" : "false") << ",\n"
           << "  \"failure\": \"" << jsonEscape(result.failure) << "\",\n"
           << "  \"hv_return_failures\": [";
    for (std::size_t index = 0; index < result.hvFailures.size(); ++index) {
        if (index != 0) output << ", ";
        output << "{\"operation\":\"" << jsonEscape(result.hvFailures[index].operation)
               << "\",\"code\":\"" << hex(static_cast<uint64_t>(result.hvFailures[index].code)) << "\"}";
    }
    output << "],\n  \"exceptions\": [";
    for (std::size_t index = 0; index < result.exceptions.size(); ++index) {
        const auto &record = result.exceptions[index];
        if (index != 0) output << ", ";
        output << "{\"exit\":" << record.exitNumber
               << ",\"reason\":" << static_cast<uint32_t>(record.reason)
               << ",\"syndrome\":\"" << hex(record.syndrome)
               << "\",\"virtual_address\":\"" << hex(record.virtualAddress)
               << "\",\"physical_address\":\"" << hex(record.physicalAddress)
               << "\",\"pc\":\"" << hex(record.pc) << "\"}";
    }
    output << "]\n}\n";
}

} // namespace

int main(int argc, char **argv) {
    Options options;
    TestResult result;
    const auto started = std::chrono::steady_clock::now();
    std::string argumentError;
    if (!parseOptions(argc, argv, options, argumentError)) {
        result.failure = argumentError;
        result.elapsedMS = 0;
        writeReport(options.reportPath, result);
        std::cerr << "native-hvf-selftest: " << argumentError << "\n";
        return 2;
    }

    std::vector<uint8_t> payload;
    if (!readPayload(options.payloadPath, payload, result.failure)) {
        writeReport(options.reportPath, result);
        std::cerr << "native-hvf-selftest: " << result.failure << "\n";
        return 2;
    }

    void *guestRAM = nullptr;
    hv_vcpu_t vcpu = 0;
    hv_vcpu_exit_t *vcpuExit = nullptr;
    bool vmLive = false;
    bool memoryLive = false;
    bool mapLive = false;
    bool vcpuLive = false;
    std::atomic<bool> guestFinished{false};
    std::atomic<bool> watchdogStop{false};
    std::atomic<bool> watchdogFired{false};
    std::atomic<hv_return_t> watchdogExitFailure{HV_SUCCESS};

    auto failHV = [&](const char *operation, hv_return_t code) {
        recordFailure(result, operation, code);
        if (result.failure.empty()) {
            result.failure = std::string(operation) + " failed with " + hex(static_cast<uint64_t>(code));
        }
    };

    hv_return_t hvResult = hv_vm_create(nullptr);
    if (hvResult != HV_SUCCESS) {
        failHV("hv_vm_create", hvResult);
        goto cleanup;
    }
    vmLive = true;
    result.vmCreated = true;

    hvResult = hv_vm_allocate(&guestRAM, kGuestRamSize, HV_ALLOCATE_DEFAULT);
    memoryLive = hvResult == HV_SUCCESS && guestRAM != nullptr;
    if (hvResult != HV_SUCCESS || guestRAM == nullptr ||
        (reinterpret_cast<uintptr_t>(guestRAM) & 0xfffull) != 0) {
        if (hvResult != HV_SUCCESS) failHV("hv_vm_allocate", hvResult);
        else result.failure = "hv_vm_allocate returned an unaligned/null pointer";
        goto cleanup;
    }
    result.hostRAMAddress = reinterpret_cast<uintptr_t>(guestRAM);
    std::memset(guestRAM, 0, kGuestRamSize);
    std::memcpy(guestRAM, payload.data(), payload.size());

    hvResult = hv_vm_map(guestRAM, kGuestRamIPA, kGuestRamSize,
                         HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC);
    if (hvResult != HV_SUCCESS) {
        failHV("hv_vm_map", hvResult);
        goto cleanup;
    }
    mapLive = true;
    result.memoryMapped = true;

    hvResult = hv_vcpu_create(&vcpu, &vcpuExit, nullptr);
    vcpuLive = hvResult == HV_SUCCESS;
    if (hvResult != HV_SUCCESS || vcpuExit == nullptr) {
        if (hvResult != HV_SUCCESS) failHV("hv_vcpu_create", hvResult);
        else result.failure = "hv_vcpu_create returned no exit structure";
        goto cleanup;
    }
    result.vcpuCreated = true;
    result.vcpuID = vcpu;

    hvResult = hv_vcpu_set_reg(vcpu, HV_REG_PC, kGuestEntryIPA);
    if (hvResult != HV_SUCCESS) {
        failHV("hv_vcpu_set_reg(PC)", hvResult);
        goto cleanup;
    }
    // EL1h with asynchronous/debug/SError/IRQ masks set.  The bare-metal
    // payload does not require a GIC, and this is the documented CPSR-shaped
    // register exposed by the ARM64 Hypervisor.framework API.
    hvResult = hv_vcpu_set_reg(vcpu, HV_REG_CPSR, 0x3c5);
    if (hvResult != HV_SUCCESS) {
        failHV("hv_vcpu_set_reg(CPSR)", hvResult);
        goto cleanup;
    }

    {
        std::thread watchdog([&]() {
            const auto deadline = std::chrono::steady_clock::now() +
                                  std::chrono::milliseconds(options.timeoutMS);
            while (!watchdogStop.load(std::memory_order_acquire) &&
                   !guestFinished.load(std::memory_order_acquire) &&
                   std::chrono::steady_clock::now() < deadline) {
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
            }
            if (!watchdogStop.load(std::memory_order_acquire) &&
                !guestFinished.load(std::memory_order_acquire)) {
                watchdogFired.store(true, std::memory_order_release);
                hv_vcpu_t id = vcpu;
                const hv_return_t exitResult = hv_vcpus_exit(&id, 1);
                if (exitResult != HV_SUCCESS) {
                    watchdogExitFailure.store(exitResult, std::memory_order_release);
                }
            }
        });

        bool runLoop = true;
        while (runLoop && !guestFinished.load(std::memory_order_acquire)) {
            hvResult = hv_vcpu_run(vcpu);
            ++result.vcpuExitCount;
            if (hvResult != HV_SUCCESS) {
                failHV("hv_vcpu_run", hvResult);
                break;
            }
            if (vcpuExit == nullptr) {
                result.failure = "hv_vcpu_run returned without an exit structure";
                break;
            }
            const uint64_t pcBeforeExit = [&]() -> uint64_t {
                uint64_t pc = 0;
                if (hv_vcpu_get_reg(vcpu, HV_REG_PC, &pc) != HV_SUCCESS) return UINT64_MAX;
                return pc;
            }();
            result.exceptions.push_back({
                static_cast<uint32_t>(result.vcpuExitCount), vcpuExit->reason,
                vcpuExit->exception.syndrome, vcpuExit->exception.virtual_address,
                vcpuExit->exception.physical_address, pcBeforeExit
            });

            if (vcpuExit->reason == HV_EXIT_REASON_CANCELED) {
                if (!watchdogFired.load(std::memory_order_acquire) && result.failure.empty()) {
                    result.failure = "vCPU canceled before guest HVC";
                } else if (result.failure.empty()) {
                    result.failure = "guest watchdog expired";
                }
                break;
            }
            if (vcpuExit->reason != HV_EXIT_REASON_EXCEPTION) {
                result.failure = "unexpected vCPU exit reason " +
                                 std::to_string(static_cast<uint32_t>(vcpuExit->reason));
                break;
            }

            const uint64_t syndrome = vcpuExit->exception.syndrome;
            const uint32_t exceptionClass = static_cast<uint32_t>((syndrome >> 26) & 0x3f);
            if (exceptionClass == 0x16) { // EC=HVC64
                result.guestHVC = true;
                guestFinished.store(true, std::memory_order_release);
                break;
            }

            // EC=0x24/0x25 are synchronous data aborts from a lower/current
            // exception level.  The payload only intentionally faults on the
            // exact byte store to the UART address.
            if (exceptionClass == 0x24 || exceptionClass == 0x25) {
                const uint32_t instructionSyndrome = static_cast<uint32_t>(syndrome & 0x01ffffff);
                const bool write = (instructionSyndrome & (1u << 6)) != 0;
                const uint32_t accessSize = 1u << ((instructionSyndrome >> 22) & 0x3u);
                const uint64_t faultAddress = vcpuExit->exception.physical_address != 0
                    ? vcpuExit->exception.physical_address
                    : vcpuExit->exception.virtual_address;
                uint64_t x0 = 0;
                uint64_t x1 = 0;
                const bool registersRead = hv_vcpu_get_reg(vcpu, HV_REG_X0, &x0) == HV_SUCCESS &&
                                           hv_vcpu_get_reg(vcpu, HV_REG_X1, &x1) == HV_SUCCESS;
                const bool pcInPayload = pcBeforeExit < payload.size() &&
                                         pcBeforeExit + sizeof(uint32_t) <= payload.size();
                uint32_t instruction = 0;
                if (pcInPayload) std::memcpy(&instruction,
                                             static_cast<uint8_t *>(guestRAM) + pcBeforeExit,
                                             sizeof(instruction));
                // STRB W0,[X1] with an unsigned zero offset.  The immediate
                // is masked out so a future payload can use a small offset.
                const bool isByteStore = (instruction & 0xffc003ffu) == 0x39000020u;
                if (write && accessSize == 1 && faultAddress == kUARTBase &&
                    registersRead && x1 == kUARTBase && pcInPayload && isByteStore) {
                    result.guestOutput.push_back(static_cast<char>(x0 & 0xff));
                    ++result.mmioTrapCount;
                    hvResult = hv_vcpu_set_reg(vcpu, HV_REG_PC, pcBeforeExit + 4);
                    if (hvResult != HV_SUCCESS) {
                        failHV("hv_vcpu_set_reg(PC after UART)", hvResult);
                        break;
                    }
                    continue;
                }
                result.failure = "unexpected data abort or out-of-bounds instruction/data access";
                break;
            }
            result.failure = "unexpected exception class " + std::to_string(exceptionClass);
            break;
        }

        watchdogStop.store(true, std::memory_order_release);
        watchdog.join();
        result.watchdogFired = watchdogFired.load(std::memory_order_acquire);
        const hv_return_t watchdogFailure = watchdogExitFailure.load(std::memory_order_acquire);
        if (watchdogFailure != HV_SUCCESS) recordFailure(result, "hv_vcpus_exit", watchdogFailure);
    }

    if (result.guestHVC && memoryLive) {
        std::memcpy(&result.sentinelObserved,
                    static_cast<uint8_t *>(guestRAM) + kSentinelIPA,
                    sizeof(result.sentinelObserved));
        result.sentinelVerified = result.sentinelObserved == result.sentinelExpected;
        result.uartVerified = result.guestOutput == "MeoMeoPlayer HVF UART\n" &&
                              result.mmioTrapCount == result.guestOutput.size();
        if (!result.sentinelVerified && result.failure.empty()) {
            result.failure = "guest RAM sentinel did not match";
        } else if (!result.uartVerified && result.failure.empty()) {
            result.failure = "UART trap output did not match payload";
        }
    }

    result.passed = result.vmCreated && result.memoryMapped && result.vcpuCreated &&
                    result.guestHVC && result.sentinelVerified && result.uartVerified &&
                    !result.watchdogFired && result.hvFailures.empty() && result.failure.empty();

cleanup:
    watchdogStop.store(true, std::memory_order_release);
    if (vcpuLive) {
        hvResult = hv_vcpu_destroy(vcpu);
        if (hvResult != HV_SUCCESS) recordFailure(result, "hv_vcpu_destroy", hvResult);
        vcpuLive = false;
    }
    if (memoryLive) {
        if (mapLive) {
            hvResult = hv_vm_unmap(kGuestRamIPA, kGuestRamSize);
            if (hvResult != HV_SUCCESS) recordFailure(result, "hv_vm_unmap", hvResult);
            mapLive = false;
        }
        hvResult = hv_vm_deallocate(guestRAM, kGuestRamSize);
        if (hvResult != HV_SUCCESS) recordFailure(result, "hv_vm_deallocate", hvResult);
        memoryLive = false;
    }
    if (vmLive) {
        hvResult = hv_vm_destroy();
        if (hvResult != HV_SUCCESS) recordFailure(result, "hv_vm_destroy", hvResult);
        vmLive = false;
    }
    result.cleanedUp = !vmLive && !memoryLive && !vcpuLive;
    result.passed = result.passed && result.cleanedUp && result.hvFailures.empty();
    result.elapsedMS = static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - started).count());
    writeReport(options.reportPath, result);

    std::cout << "{\"status\":\"" << (result.passed ? "passed" : "failed")
              << "\",\"guest_output\":\"" << jsonEscape(result.guestOutput)
              << "\",\"vcpu_exit_count\":" << result.vcpuExitCount
              << ",\"sentinel_verified\":" << (result.sentinelVerified ? "true" : "false")
              << ",\"uart_verified\":" << (result.uartVerified ? "true" : "false")
              << ",\"elapsed_ms\":" << result.elapsedMS << "}\n";
    if (!result.passed && !result.failure.empty()) {
        std::cerr << "native-hvf-selftest: " << result.failure << "\n";
    }
    return result.passed ? 0 : 1;
}
