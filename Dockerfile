FROM nvidia/cuda:12.6.0-base-ubuntu24.04

RUN apt-get update && \
    apt-get install -y --no-install-recommends bash coreutils && \
    rm -rf /var/lib/apt/lists/*

COPY gpu_fan_curve.sh /usr/local/bin/gpu_fan_curve.sh
RUN chmod +x /usr/local/bin/gpu_fan_curve.sh

# Run every 15s via a simple loop instead of cron
CMD ["bash", "-c", "while true; do /usr/local/bin/gpu_fan_curve.sh; sleep 15; done"]
