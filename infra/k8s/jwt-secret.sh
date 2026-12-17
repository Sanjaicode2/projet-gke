#!/bin/bash 
SECRET_NAME="jwt-secret"
openssl genpkey -algorithm RSA -out private_key.pem
openssl rsa -pubout -in private_key.pem -out public_key.pem

kubectl create secret generic $SECRET_NAME \
        --from-file=private_key.pem \
        --from-file=public_key.pem

rm -f private_key.pem public_key.pem 

echo "Secret Kubernetes $SECRET_NAME créé avec succès!" 