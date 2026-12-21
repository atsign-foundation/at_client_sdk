# SPIKE: a software TPM (swtpm) with tpm2-tools, for the hardware APKAM tests.
#   docker build --load -t tpm-spike-swtpm .
#   docker run -d --name tpmspike -u $(id -u):$(id -g) -v $DIR:$DIR tpm-spike-swtpm
FROM ubuntu:24.04
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends swtpm tpm2-tools && rm -rf /var/lib/apt/lists/*
RUN mkdir -p /tpmstate && chmod 777 /tpmstate
CMD ["swtpm","socket","--tpm2","--server","type=tcp,port=2321,bindaddr=127.0.0.1","--ctrl","type=tcp,port=2322,bindaddr=127.0.0.1","--tpmstate","dir=/tpmstate","--flags","not-need-init,startup-clear"]
