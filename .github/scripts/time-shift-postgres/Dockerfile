# PostgreSQL 16.16 from ci-image-mirror.yml, the same base as the regular CI service.
FROM ghcr.io/shimizu-technology/cornerstone-payroll-ci-postgres:16.16@sha256:8c56a5f8982cf54400049fdfa1887ac6c3894f9a3c2e1c96646a69a7b9751084

RUN apt-get update \
    && apt-get install -y --no-install-recommends libfaketime=0.9.10+2024-06-05+gba9ed5b2-0.6 \
    && ln -s "$(dpkg -L libfaketime | sed -n '\|/libfaketimeMT\.so\.1$|p')" /usr/local/lib/libfaketimeMT.so.1 \
    && rm -rf /var/lib/apt/lists/*

# Each process adds the same fixed offset. Disable shared state so the
# entrypoint's switch from root to postgres cannot strand its semaphore.
ENV LD_PRELOAD=/usr/local/lib/libfaketimeMT.so.1 \
    FAKETIME_DISABLE_SHM=1 \
    FAKETIME_DONT_FAKE_MONOTONIC=1 \
    NO_FAKE_STAT=1
