// Execute the PyPTO-generated first RMSNorm kernel with an external hidden tensor.
#include <pto/pto-inst.hpp>
#include "intrinsic.h"
#include "tensor.h"

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <stdexcept>
#include <vector>

namespace ub = pto::cpu::ub_gm;
extern "C" void kernel_entry(int64_t *);

namespace {
constexpr size_t columns = 5120, rows = 16;
constexpr uint64_t backing_address = 0x100000000ULL;
const ub::RunContext *active;
const ub::RunContext *current_context() { return active; }

struct Reader {
    std::vector<uint16_t> words;
    size_t calls = 0, bytes = 0;
    bool reject = false;
};

int read_hidden(void *context, uint64_t request, uint64_t binding, uint64_t address,
                void *dst, uint64_t count) {
    auto &reader = *static_cast<Reader *>(context);
    const uint64_t size = reader.words.size() * sizeof(uint16_t);
    if (reader.reject || request != 1 || binding != 1 || address < backing_address)
        return -1;
    const uint64_t offset = address - backing_address;
    if (offset > size || count > size - offset)
        return -1;
    std::memcpy(dst, reinterpret_cast<const char *>(reader.words.data()) + offset, count);
    ++reader.calls;
    reader.bytes += count;
    return 0;
}
}  // namespace

int main() {
    Reader reader{std::vector<uint16_t>(rows * columns, 0)};
    std::vector<uint16_t> result(rows * columns, 0x7fc0), weights(columns);
    for (size_t col = 0; col < columns; ++col) {
        reader.words[col] = col % 3 ? 0x4000 : 0xc000;  // +2 or -2; remaining rows are padding.
        weights[col] = col % 7 ? 0x3f80 : 0x3f00;       // Qwen3.8 gamma = 1 + weight.
    }
    const uint64_t bytes = reader.words.size() * sizeof(uint16_t);
    ub::Binding binding{1, 1, ub::kApertureBase, bytes, backing_address, bytes,
                        uint32_t(ub::Access::Read), 0, 1};
    ub::AccessOps ops{read_hidden, nullptr, nullptr};
    ub::RunContext context{1, &binding, 1, &ops, &reader};
    active = &context;
    ub::installRunContextProvider(current_context);

    Tensor hidden{}, normalized{}, weight{};
    hidden.buffer.addr = binding.aperture_base;
    normalized.buffer.addr = reinterpret_cast<uintptr_t>(result.data());
    weight.buffer.addr = reinterpret_cast<uintptr_t>(weights.data());
    LocalContext local{};
    local.block_num = 1;
    std::array<int64_t, SPMD_LOCAL_CONTEXT_INDEX + 1> args{};
    args[0] = reinterpret_cast<intptr_t>(&hidden);
    args[1] = reinterpret_cast<intptr_t>(&normalized);
    args[2] = reinterpret_cast<intptr_t>(&weight);
    args[SPMD_LOCAL_CONTEXT_INDEX] = reinterpret_cast<intptr_t>(&local);
    kernel_entry(args.data());
    for (size_t i = 0; i < result.size(); ++i) {
        const uint16_t gamma = i % 7 ? 0x4000 : 0x3fc0;  // 2 or 1.5 after BF16 rounding.
        const uint16_t expected = i < columns ? gamma | (reader.words[i] & 0x8000) : 0;
        if (result[i] != expected) {
            std::fprintf(stderr, "BF16 RMSNorm element %zu: expected %04x, got %04x\n",
                         i, expected, result[i]);
            return 1;
        }
    }
    if (reader.calls == 0 || reader.bytes < bytes)
        throw std::runtime_error("generated kernel did not read the mapped input");
    reader.reject = true;
    try {
        kernel_entry(args.data());
    } catch (const ub::Error &error) {
        if (error.code() != ub::ErrorCode::CallbackFailed) throw;
        ub::installRunContextProvider(nullptr);
        std::printf("generated_rmsnorm=pass checked_elements=%zu remote_reads=%zu "
                    "remote_bytes=%zu rejected_read=pass\n", result.size(), reader.calls, reader.bytes);
        return 0;
    }
    throw std::runtime_error("generated kernel accepted a rejected read");
}
