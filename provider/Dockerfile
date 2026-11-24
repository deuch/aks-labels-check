FROM mcr.microsoft.com/azurelinux/base/python:3.12

WORKDIR /app
COPY requirements.txt .
RUN python3 -m pip install --no-cache-dir -r requirements.txt
COPY app.py .

LABEL org.opencontainers.image.source="https://github.com/contoso/aks-labels-check" \
      com.contoso.team="platform" \
      com.contoso.classification="internal"

USER 65532:65532
EXPOSE 8443
ENTRYPOINT ["python3", "app.py"]
