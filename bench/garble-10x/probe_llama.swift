import Foundation
import Metal
import llama

private let metalDevice = MTLCreateSystemDefaultDevice()

func mem() -> (fp: Double, peak: Double, metal: Double) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    let mb = 1.0 / 1_048_576.0
    return (Double(info.phys_footprint) * mb, Double(info.ledger_phys_footprint_peak) * mb, Double(metalDevice?.currentAllocatedSize ?? 0) * mb)
}

func nowNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

@main
struct ProbeLlama {
    static func main() {
        let modelPath = CommandLine.arguments[1]
        llama_log_set({ _, _, _ in }, nil)
        llama_backend_init()
        let m0 = mem()
        var mp = llama_model_default_params()
        mp.n_gpu_layers = -1
        let model = llama_model_load_from_file(modelPath, mp)!
        let m1 = mem()
        print(String(format: "model loaded: fp=%.1f metal=%.1f MB (model delta: fp=+%.1f metal=+%.1f)", m1.fp, m1.metal, m1.fp - m0.fp, m1.metal - m0.metal))

        struct Config {
            var name: String
            var nCtx: UInt32
            var nBatch: UInt32
            var nUbatch: UInt32
            var nSeq: UInt32
            var nOut: UInt32
            var swaFull: Bool
            var kvUnified: Bool
            var q8KV: Bool
            var flashAttn: llama_flash_attn_type
        }
        let configs: [Config] = [
            Config(name: "CURRENT (2048,b512,u512,s128,out0,swa1)", nCtx: 2048, nBatch: 512, nUbatch: 512, nSeq: 128, nOut: 0, swaFull: true, kvUnified: true, q8KV: false, flashAttn: LLAMA_FLASH_ATTN_TYPE_AUTO),
            Config(name: "out=128,u=64 (2048,b512,s128)", nCtx: 2048, nBatch: 512, nUbatch: 64, nSeq: 128, nOut: 128, swaFull: true, kvUnified: true, q8KV: false, flashAttn: LLAMA_FLASH_ATTN_TYPE_AUTO),
            Config(name: "out=32,u=32,ctx=1024,s=32,swa1", nCtx: 1024, nBatch: 256, nUbatch: 32, nSeq: 32, nOut: 32, swaFull: true, kvUnified: true, q8KV: false, flashAttn: LLAMA_FLASH_ATTN_TYPE_AUTO),
            Config(name: "out=16,u=32,ctx=512,s=16,swa1", nCtx: 512, nBatch: 256, nUbatch: 32, nSeq: 16, nOut: 16, swaFull: true, kvUnified: true, q8KV: false, flashAttn: LLAMA_FLASH_ATTN_TYPE_AUTO),
            Config(name: "out=16,u=32,ctx=512,s=16,swa0", nCtx: 512, nBatch: 256, nUbatch: 32, nSeq: 16, nOut: 16, swaFull: false, kvUnified: true, q8KV: false, flashAttn: LLAMA_FLASH_ATTN_TYPE_AUTO),
            Config(name: "out=16,u=32,ctx=512,s=16,q8KV,fa1", nCtx: 512, nBatch: 256, nUbatch: 32, nSeq: 16, nOut: 16, swaFull: true, kvUnified: true, q8KV: true, flashAttn: LLAMA_FLASH_ATTN_TYPE_ENABLED),
            Config(name: "out=16,u=32,ctx=512,s=16,swa0,q8KV,fa1", nCtx: 512, nBatch: 256, nUbatch: 32, nSeq: 16, nOut: 16, swaFull: false, kvUnified: true, q8KV: true, flashAttn: LLAMA_FLASH_ATTN_TYPE_ENABLED),
            Config(name: "out=8,u=32,ctx=384,s=8,swa0,q8KV,fa1", nCtx: 384, nBatch: 256, nUbatch: 32, nSeq: 8, nOut: 8, swaFull: false, kvUnified: true, q8KV: true, flashAttn: LLAMA_FLASH_ATTN_TYPE_ENABLED),
            Config(name: "out=8,u=16,ctx=512,s=8,swa1,q8KV,fa1", nCtx: 512, nBatch: 256, nUbatch: 16, nSeq: 8, nOut: 8, swaFull: true, kvUnified: true, q8KV: true, flashAttn: LLAMA_FLASH_ATTN_TYPE_ENABLED),
            Config(name: "Engine-like (ctx=900,b32,u32,s1,out1)", nCtx: 900, nBatch: 32, nUbatch: 32, nSeq: 1, nOut: 1, swaFull: true, kvUnified: true, q8KV: false, flashAttn: LLAMA_FLASH_ATTN_TYPE_AUTO),
            Config(name: "Shared Engine+Fixer (ctx=900,b32,u32,s16,out16,q8KV)", nCtx: 900, nBatch: 32, nUbatch: 32, nSeq: 16, nOut: 16, swaFull: true, kvUnified: true, q8KV: true, flashAttn: LLAMA_FLASH_ATTN_TYPE_ENABLED),
            Config(name: "Shared Engine+Fixer (ctx=900,b32,u32,s16,out16,f16)", nCtx: 900, nBatch: 32, nUbatch: 32, nSeq: 16, nOut: 16, swaFull: true, kvUnified: true, q8KV: false, flashAttn: LLAMA_FLASH_ATTN_TYPE_AUTO),
        ]

        let vocab = llama_model_get_vocab(model)!
        let nVocab = Int(llama_vocab_n_tokens(vocab))
        var promptTokens = [llama_token](repeating: 0, count: 128)
        let promptStr = "We were talking about grabbing dinner later today near the station after work finishes around seven."
        let nPrompt = Int(llama_tokenize(vocab, promptStr, Int32(promptStr.utf8.count), &promptTokens, 128, true, false))
        promptTokens = Array(promptTokens.prefix(nPrompt))

        for cfg in configs {
            var cp = llama_context_default_params()
            cp.n_ctx = cfg.nCtx
            cp.n_batch = cfg.nBatch
            cp.n_ubatch = cfg.nUbatch
            cp.n_seq_max = cfg.nSeq
            cp.n_outputs_max = cfg.nOut
            cp.swa_full = cfg.swaFull
            cp.kv_unified = cfg.kvUnified
            cp.no_perf = true
            cp.flash_attn_type = cfg.flashAttn
            if cfg.q8KV {
                cp.type_k = GGML_TYPE_Q8_0
                cp.type_v = GGML_TYPE_Q8_0
            }
            let mbefore = mem()
            guard let ctx = llama_init_from_model(model, cp) else {
                print("FAIL init: \(cfg.name)")
                continue
            }
            let mafter = mem()

            // Warmup prefill + measure batch sizes 1, 4, 8, 16 (with full sync via logits read)
            let memory = llama_get_memory(ctx)
            var batch = llama_batch_init(Int32(cfg.nBatch), 0, 1)
            for i in 0..<nPrompt {
                batch.token[i] = promptTokens[i]
                batch.pos[i] = Int32(i)
                batch.n_seq_id[i] = 1
                batch.seq_id[i]![0] = 0
                batch.logits[i] = (i == nPrompt - 1) ? 1 : 0
            }
            batch.n_tokens = Int32(nPrompt)
            let tp0 = nowNs()
            _ = llama_decode(ctx, batch)
            let _ = llama_get_logits_ith(ctx, Int32(nPrompt - 1))![0]
            let prefillMs = Double(nowNs() - tp0) / 1e6

            var timings: [String] = []
            for bs in [1, 4, 8, 16] where UInt32(bs) <= cfg.nSeq && (cfg.nOut == 0 || UInt32(bs) <= cfg.nOut) {
                for s in 1..<bs { llama_memory_seq_cp(memory, 0, Int32(s), -1, -1) }
                // 1 warmup + 5 timed
                var times: [Double] = []
                for rep in 0..<6 {
                    for s in 0..<bs {
                        batch.token[s] = promptTokens[1]
                        batch.pos[s] = Int32(nPrompt + rep)
                        batch.n_seq_id[s] = 1
                        batch.seq_id[s]![0] = Int32(s)
                        batch.logits[s] = 1
                    }
                    batch.n_tokens = Int32(bs)
                    let t0 = nowNs()
                    let rc = llama_decode(ctx, batch)
                    var sink: Float = 0
                    if rc == 0 {
                        for s in 0..<bs {
                            let p = llama_get_logits_ith(ctx, Int32(s))!
                            sink += p[0] + p[nVocab - 1]
                        }
                    }
                    let dt = Double(nowNs() - t0) / 1e6
                    if rep > 0 && sink.isFinite { times.append(dt) }
                }
                for s in 1..<bs { llama_memory_seq_rm(memory, Int32(s), -1, -1) }
                llama_memory_seq_rm(memory, 0, Int32(nPrompt), -1)
                times.sort()
                timings.append(String(format: "b%d=%.1fms", bs, times[times.count / 2]))
            }
            let mrun = mem()
            print(String(format: "%-52s | +fp=%5.1fMB +metal=%6.1fMB (run +fp=%5.1f +metal=%6.1f) | prefill(%d)=%4.1fms | %@",
                         (cfg.name as NSString).utf8String!,
                         mafter.fp - mbefore.fp, mafter.metal - mbefore.metal,
                         mrun.fp - mbefore.fp, mrun.metal - mbefore.metal,
                         nPrompt, prefillMs, timings.joined(separator: " ")))
            llama_batch_free(batch)
            llama_free(ctx)
        }
        llama_model_free(model)
    }
}
