#!/bin/bash
#SBATCH --job-name=gpu-matmul
#SBATCH --partition=gpu
#SBATCH --gres=gpu:1
#SBATCH --cpus-per-task=4
#SBATCH --mem=8G
#SBATCH --time=00:10:00
#SBATCH --output=/home/alekseev.sasha0204/slurm-gpu-demo/slurm-%j.out

set -e
echo "### Slurm GPU job ###"
echo "host         : $(hostname)"
echo "job id       : $SLURM_JOB_ID"
echo "partition    : $SLURM_JOB_PARTITION"
echo "gres req     : $SLURM_JOB_GRES"
echo "CUDA_VISIBLE_DEVICES (set by Slurm GRES) : $CUDA_VISIBLE_DEVICES"
echo "----------------------------------------------"

DRV=/run/nvidia/driver
export PATH=$DRV/usr/bin:$PATH
export LD_LIBRARY_PATH=$DRV/usr/lib/x86_64-linux-gnu:$LD_LIBRARY_PATH

echo "### nvidia-smi ###"
nvidia-smi --query-gpu=name,memory.total,driver_version,temperature.gpu --format=csv,noheader

echo "### PyTorch matmul-бенчмарк ###"
sudo ctr -n k8s.io run --rm \
  --device /dev/nvidia0 --device /dev/nvidiactl --device /dev/nvidia-uvm \
  --mount type=bind,src=$DRV/usr/lib/x86_64-linux-gnu,dst=/host-nvidia-libs,options=rbind:ro \
  --mount type=bind,src=/home/alekseev.sasha0204/slurm-gpu-demo,dst=/work,options=rbind:ro \
  --env LD_LIBRARY_PATH=/host-nvidia-libs \
  --env CUDA_VISIBLE_DEVICES=$CUDA_VISIBLE_DEVICES \
  --env MATRIX_SIZE=8192 --env STEPS=50 \
  docker.io/pytorch/pytorch:2.5.1-cuda12.4-cudnn9-runtime \
  slurm-gpu-bench-$SLURM_JOB_ID \
  python /work/gpu_bench.py

echo "job finished"
