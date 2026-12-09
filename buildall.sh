podman build -t openmrs:trojan-0.2 -f openmrs/Dockerfile-trojan openmrs/openmrs

./openmrs/build.sh infoiplitin/openmrs:iplit-1.2.0-1200-03 openmrs:trojan-0.2 openmrs:ulysses-0.4

./systemdate/build.sh
./proxy/build.sh