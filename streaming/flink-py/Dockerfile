FROM flink:1.17.2-scala_2.12

USER root

RUN sed -i 's|http://archive.ubuntu.com/ubuntu|https://mirrors.aliyun.com/ubuntu|g' /etc/apt/sources.list \
    && sed -i 's|http://security.ubuntu.com/ubuntu|https://mirrors.aliyun.com/ubuntu|g' /etc/apt/sources.list

RUN set -eux; \
    for i in 1 2 3 4 5; do apt-get update && break || sleep 5; done \
    && apt-get install -y --no-install-recommends python3 python3-pip ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*

RUN pip3 install --no-cache-dir \
    apache-flink==1.17.2 \
    requests==2.32.3 \
    jsonschema==4.23.0

RUN curl -fsSL \
    https://repo1.maven.org/maven2/org/apache/flink/flink-connector-kafka/1.17.2/flink-connector-kafka-1.17.2.jar \
    -o /opt/flink/lib/flink-connector-kafka-1.17.2.jar

RUN curl -fsSL \
    https://repo1.maven.org/maven2/org/apache/kafka/kafka-clients/3.2.3/kafka-clients-3.2.3.jar \
    -o /opt/flink/lib/kafka-clients-3.2.3.jar

USER flink
