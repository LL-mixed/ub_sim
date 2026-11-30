CC = aarch64-linux-gnu-gcc
CFLAGS ?= -O2 -Wall -Wextra -static -DLINGQU_SHMEM_MANAGED_MAPPING -pthread
ROOT := ../..
# mem_service lives in the root-level Git submodule. Override MEM_SERVICE_ROOT
# only when intentionally validating another standalone checkout.
MEM_SERVICE_ROOT ?= $(abspath $(ROOT)/../../mem_service)
MEM_SERVICE := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_module.c
MEM_SERVICE_CLUSTER_UTILS := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_cluster_utils.c
MEM_SERVICE_CLUSTER_PAYLOAD := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_cluster_payload.c
MEM_SERVICE_CLUSTER_READ := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_cluster_read.c
MEM_SERVICE_CLUSTER_RUNTIME := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_cluster_runtime.c
MEM_SERVICE_CLUSTER_QUEUE := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_cluster_queue.c
MEM_SERVICE_CLUSTER_OBSERVE := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_cluster_observe.c
MEM_SERVICE_OBMM_OBJECT_FLOW := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_obmm_object_flow.c
MEM_SERVICE_CLIENT := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_client.c
MEM_SERVICE_WIRE_CLIENT := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_wire_client.c
MEM_SERVICE_METADATA := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_metadata.c
MEM_SERVICE_ALLOCATION := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_allocation.c
MEM_SERVICE_PROVIDER_DIRECTORY := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_provider_directory.c
MEM_SERVICE_PROVIDER := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_provider.c
MEM_SERVICE_KEYS := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_keys.c
MEM_SERVICE_OBJECT_REFS := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_object_refs.c
MEM_SERVICE_OBMM_OBJECTS := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_obmm_objects.c
MEM_SERVICE_MAPPING_OWNER := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_mapping_owner.c
MEM_SERVICE_PROVIDER_OBMM := $(MEM_SERVICE_ROOT)/components/mem_service/providers/mem_service_provider_obmm.c
MEM_SERVICE_UB_SSD_GSVA_BACKEND := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_ub_ssd_gsva_backend.c
MEM_SERVICE_UB_SSD_GSVA_IO := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_ub_ssd_gsva_io.c
MEM_SERVICE_RECORDS := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_records.c
MEM_SERVICE_PROFILE := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_profile.c
MEM_SERVICE_DEEPSEEK_V4_FLASH := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_deepseek_v4_flash.c
MEM_SERVICE_EXPERT_ROUTE_FLOW := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_expert_route_flow.c
MEM_SERVICE_EXPERT_CACHE := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_expert_cache.c
MEM_SERVICE_QWEN3_RECORDS := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_qwen3_records.c
MEM_SERVICE_QWEN3_RUNTIME := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_qwen3_runtime.c
MEM_SERVICE_MODEL_DECODE_BARRIER := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_model_decode_barrier.c
MEM_SERVICE_MODEL_RANGE_KV_STATE_FLOW := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_model_range_kv_state_flow.c
MEM_SERVICE_MODEL_TERMINAL_TOKEN_FLOW := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_model_terminal_token_flow.c
MEM_SERVICE_MODEL_RANGE_WAIT_FLOW := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_model_range_wait_flow.c
MEM_SERVICE_MODEL_RANGE_PUBLISH_FLOW := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_model_range_publish_flow.c
MEM_SERVICE_QWEN3_ENGRAM_PUBLISH_FLOW := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_qwen3_engram_publish_flow.c
MEM_SERVICE_QWEN3_ENGRAM_WAIT_FLOW := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_qwen3_engram_wait_flow.c
MEM_SERVICE_QWEN3 := $(MEM_SERVICE_ROOT)/components/mem_service/mem_service_qwen3.c
LLM_INFER := $(ROOT)/components/llm_infer/llm_infer.c
LINGQU_SHMEM_PTO_DIR := $(ROOT)/libs/lingqu_shmem_pto
LINGQU_SHMEM_PTO_SRCS := \
	$(LINGQU_SHMEM_PTO_DIR)/deepseek_v4_flash_managed_direct_guest.c \
	$(LINGQU_SHMEM_PTO_DIR)/deepseek_v4_flash_managed_serving_guest.c \
	$(LINGQU_SHMEM_PTO_DIR)/lingqu_model_direct_guest.c \
	$(LINGQU_SHMEM_PTO_DIR)/qwen3_managed_direct_guest.c \
	$(LINGQU_SHMEM_PTO_DIR)/qwen3_managed_serving_guest.c \
	$(LINGQU_SHMEM_PTO_DIR)/qwen3_pto_guest.c \
	$(LINGQU_SHMEM_PTO_DIR)/w5_managed_model_guest.c \
	$(LINGQU_SHMEM_PTO_DIR)/w5_managed_object_guest.c \
	$(LINGQU_SHMEM_PTO_DIR)/w5_managed_request_guest.c \
	$(LINGQU_SHMEM_PTO_DIR)/w5_managed_runtime_obmm.c \
	$(LINGQU_SHMEM_PTO_DIR)/w5_managed_serving_guest.c \
	$(LINGQU_SHMEM_PTO_DIR)/w5_managed_rank_io.c \
	$(ROOT)/components/llm_infer/llm_sampler.c \
	$(LINGQU_SHMEM_PTO_DIR)/lingqu_shmem.c \
	$(LINGQU_SHMEM_PTO_DIR)/lingqu_shmem_pto_guest.c \
	$(LINGQU_SHMEM_PTO_DIR)/lingqu_shmem_pto_endpoint.c \
	$(LINGQU_SHMEM_PTO_DIR)/lingqu_shmem_mem_service.c \
	$(LINGQU_SHMEM_PTO_DIR)/lingqu_shmem_mem_service_obmm.c \
	$(ROOT)/libs/obmm_async/obmm_async.c \
	$(ROOT)/libs/obmm_async/obmm_async_aarch64.S

include ../../common/libobmm.mk

all: linqu_llm_infer

linqu_llm_infer: llm_infer.c $(MEM_SERVICE) $(MEM_SERVICE_CLUSTER_UTILS) $(MEM_SERVICE_CLUSTER_PAYLOAD) $(MEM_SERVICE_CLUSTER_READ) $(MEM_SERVICE_CLUSTER_RUNTIME) $(MEM_SERVICE_CLUSTER_QUEUE) $(MEM_SERVICE_CLUSTER_OBSERVE) $(MEM_SERVICE_OBMM_OBJECT_FLOW) $(MEM_SERVICE_CLIENT) $(MEM_SERVICE_WIRE_CLIENT) $(MEM_SERVICE_METADATA) $(MEM_SERVICE_ALLOCATION) $(MEM_SERVICE_PROVIDER_DIRECTORY) $(MEM_SERVICE_PROVIDER) $(MEM_SERVICE_KEYS) $(MEM_SERVICE_OBJECT_REFS) $(MEM_SERVICE_OBMM_OBJECTS) $(MEM_SERVICE_MAPPING_OWNER) $(MEM_SERVICE_PROVIDER_OBMM) $(MEM_SERVICE_UB_SSD_GSVA_BACKEND) $(MEM_SERVICE_UB_SSD_GSVA_IO) $(MEM_SERVICE_RECORDS) $(MEM_SERVICE_PROFILE) $(MEM_SERVICE_DEEPSEEK_V4_FLASH) $(MEM_SERVICE_EXPERT_ROUTE_FLOW) $(MEM_SERVICE_EXPERT_CACHE) $(MEM_SERVICE_QWEN3_RECORDS) $(MEM_SERVICE_QWEN3_RUNTIME) $(MEM_SERVICE_MODEL_DECODE_BARRIER) $(MEM_SERVICE_MODEL_RANGE_KV_STATE_FLOW) $(MEM_SERVICE_MODEL_TERMINAL_TOKEN_FLOW) $(MEM_SERVICE_MODEL_RANGE_WAIT_FLOW) $(MEM_SERVICE_MODEL_RANGE_PUBLISH_FLOW) $(MEM_SERVICE_QWEN3_ENGRAM_PUBLISH_FLOW) $(MEM_SERVICE_QWEN3_ENGRAM_WAIT_FLOW) $(MEM_SERVICE_QWEN3) $(LLM_INFER) $(LINGQU_SHMEM_PTO_SRCS)
	$(CC) $(CFLAGS) -I$(ROOT) -I$(ROOT)/.. -I$(ROOT)/libs/obmm_queue -I$(ROOT)/apps/obmm_queue -I$(MEM_SERVICE_ROOT) -I$(MEM_SERVICE_ROOT)/libs/obmm_queue -I$(LINGQU_SHMEM_PTO_DIR) -I$(ROOT)/libs/obmm_async -I$(ROOT)/../../crates/sim-qemu/include $(OBMM_CFLAGS) $^ $(OBMM_SRCS) $(OBMM_LDLIBS) -lm -o $@

clean:
	rm -f linqu_llm_infer libw5_pypto_rank.so

W5_RANK_SRCS := \
	$(LLM_INFER) $(ROOT)/components/llm_infer/llm_sampler.c \
	$(addprefix $(LINGQU_SHMEM_PTO_DIR)/,w5_pypto_rank.c w5_pypto_worker.c \
	w5_managed_rank_io.c w5_managed_model_guest.c w5_managed_object_guest.c \
	w5_managed_request_guest.c w5_managed_runtime_obmm.c w5_managed_serving_guest.c \
	w5_managed_timing.c lingqu_shmem_pto_endpoint.c lingqu_shmem_mem_service.c \
	lingqu_shmem_mem_service_obmm.c lingqu_shmem.c lingqu_shmem_pto_guest.c) \
	$(ROOT)/libs/obmm_async/obmm_async.c $(ROOT)/libs/obmm_async/obmm_async_aarch64.S \
	$(MEM_SERVICE_CLIENT) $(MEM_SERVICE_WIRE_CLIENT) $(MEM_SERVICE_METADATA) \
	$(MEM_SERVICE_ALLOCATION) $(MEM_SERVICE_PROVIDER_DIRECTORY) $(MEM_SERVICE_PROVIDER) \
	$(MEM_SERVICE_KEYS) $(MEM_SERVICE_OBJECT_REFS) $(MEM_SERVICE_OBMM_OBJECTS) \
	$(MEM_SERVICE_MAPPING_OWNER) $(MEM_SERVICE_PROVIDER_OBMM) $(MEM_SERVICE_RECORDS) \
	$(MEM_SERVICE) $(MEM_SERVICE_CLUSTER_UTILS) $(MEM_SERVICE_CLUSTER_PAYLOAD) \
	$(MEM_SERVICE_CLUSTER_READ) $(MEM_SERVICE_CLUSTER_RUNTIME) $(MEM_SERVICE_CLUSTER_QUEUE) \
	$(MEM_SERVICE_CLUSTER_OBSERVE) $(MEM_SERVICE_OBMM_OBJECT_FLOW) $(MEM_SERVICE_PROFILE) \
	$(MEM_SERVICE_UB_SSD_GSVA_BACKEND) $(MEM_SERVICE_UB_SSD_GSVA_IO) \
	$(MEM_SERVICE_QWEN3_RECORDS) $(MEM_SERVICE_QWEN3_RUNTIME) $(MEM_SERVICE_QWEN3)

W5_RANK_LIBRARY ?= libw5_pypto_rank.so
w5-pypto-rank: $(W5_RANK_LIBRARY)

$(W5_RANK_LIBRARY): $(W5_RANK_SRCS) $(OBMM_SRCS) \
	$(wildcard $(LINGQU_SHMEM_PTO_DIR)/*.h $(ROOT)/components/llm_infer/*.h)
	$(CC) $(filter-out -static,$(CFLAGS)) -fPIC -shared -Wl,-z,defs \
		-I$(ROOT) -I$(ROOT)/.. -I$(ROOT)/libs/obmm_queue -I$(ROOT)/apps/obmm_queue \
		-I$(MEM_SERVICE_ROOT) -I$(MEM_SERVICE_ROOT)/libs/obmm_queue \
		-I$(LINGQU_SHMEM_PTO_DIR) -I$(ROOT)/libs/obmm_async \
		-I$(ROOT)/../../crates/sim-qemu/include $(OBMM_CFLAGS) \
		$(W5_RANK_SRCS) $(OBMM_SRCS) $(OBMM_LDLIBS) -lm -o $@

.PHONY: all clean w5-pypto-rank
