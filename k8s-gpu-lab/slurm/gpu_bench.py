import os
import time
import statistics
import torch

N = int(os.environ.get("MATRIX_SIZE", "8192"))
STEPS = int(os.environ.get("STEPS", "50"))
WARMUP = 5

print("torch", torch.__version__, "cuda_available", torch.cuda.is_available(), flush=True)

assert torch.cuda.is_available(), "CUDA not available inside Slurm job"

dev = torch.device("cuda:0")
print("gpu", torch.cuda.get_device_name(0), "| CUDA_VISIBLE_DEVICES=", os.environ.get("CUDA_VISIBLE_DEVICES"), flush=True)

A=torch.randn(N, N, device=dev)
B=torch.randn(N, N, device=dev)

for _ in range(WARMUP):
    C = torch.matmul(A, B)
torch.cuda.synchronize()

ts=[]
for _ in range(STEPS):
    t = time.time()
    C = torch.matmul(A, B)
    torch.cuda.synchronize()
    ts.append(time.time() - t)

avg = statistics.mean(ts)
tflops = (2.0 * N**3) / avg / 1e12

print(f"matrix={N} steps={STEPS} avg_step={avg:.6f}s throughput={tflops:.2f} TFLOPS", flush=True)
print(f"peak_mem={torch.cuda.max_memory_allocated()/1024**3:.3f} GiB", flush=True)
print("SLURM_GPU_JOB_OK", flush=True)
