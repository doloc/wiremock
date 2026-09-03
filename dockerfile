FROM holomekc/wiremock-gui:latest
COPY mappings /home/wiremock/mappings
COPY __files /home/wiremock/__files
EXPOSE 8080
