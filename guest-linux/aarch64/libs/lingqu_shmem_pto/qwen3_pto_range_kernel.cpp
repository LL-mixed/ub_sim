#include "qwen3_pto_range.hpp"
#include "tensor.h"
#include <cstring>

namespace qp = lingqu::qwen3_pto;

// Records refer to read-only host shard mappings held by the native caller
// until dispatch completes. Guest bindings cannot supply this tensor.
class MappedConstants {
    const uint8_t *next_;
    uint64_t remaining_;
    static constexpr uint64_t kRecordBytes = 24;
public:
    explicit MappedConstants(const ChipTensor &tensor) {
        qp::require(tensor.ndims == 1 && tensor.dtype == DataType::UINT8 &&
                    tensor.strides[0] == 1 && tensor.start_offset <= tensor.buffer.size &&
                    tensor.extent_elem() <= tensor.buffer.size - tensor.start_offset &&
                    tensor.extent_elem() % kRecordBytes == 0);
        next_ = reinterpret_cast<const uint8_t *>(tensor.buffer.addr + tensor.start_offset);
        remaining_ = tensor.extent_elem();
    }
    qp::View take(uint32_t rows, uint32_t cols) {
        qp::require(remaining_ >= kRecordBytes);
        uint64_t record[3];
        std::memcpy(record, next_, sizeof(record));
        qp::require(record[2] <= uint64_t(qp::DType::BF16));
        const auto dtype = static_cast<qp::DType>(record[2]);
        const uint64_t width = dtype == qp::DType::F32 ? 4 : 2;
        qp::require(record[0] % width == 0 && record[1] == uint64_t(rows) * cols * width);
        qp::View view{record[0], rows, cols, cols, 1, dtype};
        view.validate();
        next_ += kRecordBytes;
        remaining_ -= kRecordBytes;
        return view;
    }
    void finish() const { qp::require(remaining_ == 0); }
};

static qp::View matrix(const ChipTensor &t) {
    qp::require((t.ndims == 1 || t.ndims == 2) &&
                (t.dtype == DataType::FLOAT32 || t.dtype == DataType::FLOAT16));
    const uint64_t width = t.dtype == DataType::FLOAT32 ? 4 : 2;
    qp::require(t.start_offset <= t.buffer.size / width &&
                t.extent_elem() <= t.buffer.size / width - t.start_offset);
    qp::View v{t.buffer.addr + t.start_offset * width,
        t.ndims == 1 ? 1 : t.shapes[0], t.ndims == 1 ? t.shapes[0] : t.shapes[1],
        t.ndims == 1 ? t.shapes[0] : t.strides[0],
        t.ndims == 1 ? t.strides[0] : t.strides[1],
        width == 4 ? qp::DType::F32 : qp::DType::F16};
    v.validate();
    return v;
}

#ifndef __aicore__
#define __aicore__ [aicore]
#endif

extern "C" __aicore__ __attribute__((always_inline)) void kernel_entry(int64_t *args) {
    qp::View views[6];
    for (size_t i = 0; i < 6; ++i)
        views[i] = matrix(*reinterpret_cast<const ChipTensor *>(args[i]));
    MappedConstants constants(*reinterpret_cast<const ChipTensor *>(args[6]));
    uint32_t s[12];
    for (size_t i = 0; i < 12; ++i) {
        qp::require(uint64_t(args[7 + i]) <= UINT32_MAX);
        s[i] = uint32_t(args[7 + i]);
    }
    float scale;
    std::memcpy(&scale, &s[11], sizeof(scale));
    qp::RangeGeometry g{s[0], s[1], s[2], s[3], s[4],
                        {s[5], s[6], s[7], s[8], s[9], scale}, s[10]};
    const uint64_t local_kv_workspace = uint64_t(args[19]);
    const uint64_t copy_hidden_input = uint64_t(args[20]);
    qp::require(local_kv_workspace <= 1 && copy_hidden_input <= 1);
    qp::decoder_range(g, views, constants, local_kv_workspace == 1, copy_hidden_input == 1);
}
