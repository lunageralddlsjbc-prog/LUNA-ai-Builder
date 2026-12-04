FROM eclipse-temurin:17-jdk-jammy

RUN apt-get update && apt-get install -y \
    python3 python3-pip wget curl unzip git cmake build-essential \
    && rm -rf /var/lib/apt/lists/*

# Build llama.cpp server (CPU-portable) for $0/mo HF Docker Spaces
RUN git clone --depth 1 https://github.com/ggml-org/llama.cpp.git /opt/llama.cpp \
    && cmake -S /opt/llama.cpp -B /opt/llama.cpp/build -DGGML_NATIVE=OFF -DLLAMA_CURL=OFF -DLLAMA_BUILD_TESTS=OFF \
    && cmake --build /opt/llama.cpp/build --target llama-server -j$(nproc) \
    && cp /opt/llama.cpp/build/bin/llama-server /usr/local/bin/llama-server \
    && rm -rf /opt/llama.cpp

# Install Android SDK 35 + Build Tools (aapt2, d8, zipalign, apksigner)
ENV ANDROID_HOME=/opt/android-sdk
ENV PATH="${PATH}:${ANDROID_HOME}/cmdline-tools/latest/bin:${ANDROID_HOME}/build-tools/35.0.0"

RUN mkdir -p ${ANDROID_HOME}/cmdline-tools \
    && wget -q https://dl.google.com/android/repository/commandlinetools-linux-11076708_latest.zip -O /tmp/cmd.zip \
    && unzip -q /tmp/cmd.zip -d ${ANDROID_HOME}/cmdline-tools \
    && mv ${ANDROID_HOME}/cmdline-tools/cmdline-tools ${ANDROID_HOME}/cmdline-tools/latest \
    && rm /tmp/cmd.zip \
    && yes | sdkmanager --licenses > /dev/null \
    && sdkmanager "platform-tools" "platforms;android-35" "build-tools;35.0.0"

# Non-root user UID 1000 required by Hugging Face Spaces
RUN useradd -m -u 1000 user
WORKDIR /app

COPY requirements.txt .
RUN pip3 install --no-cache-dir -r requirements.txt

RUN keytool -genkeypair -v \
    -keystore /app/luna_debug.p12 \
    -storetype PKCS12 \
    -alias luna \
    -keyalg RSA -keysize 2048 -validity 10000 \
    -storepass android -keypass android \
    -dname "CN=Luna AI Online,O=Luna,C=PH"

COPY main.py entrypoint.sh ./
RUN chmod +x /app/entrypoint.sh && chown -R user:user /app /opt/android-sdk

USER user
ENV HOME=/home/user
ENV PORT=7860
EXPOSE 7860

CMD ["/app/entrypoint.sh"]
