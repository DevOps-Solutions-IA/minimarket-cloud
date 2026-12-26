"""Test-only ephemeral strict X.509 identity fixture (never deployed)."""
import hashlib,ssl,subprocess
def openssl(*args):
    subprocess.run(["openssl",*map(str,args)],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=15)
def credentials(p):
    ca=p/"ca.pem";cak=p/"ca.key"
    openssl("req","-x509","-newkey","rsa:2048","-nodes","-days","1","-subj","/CN=B18 laboratory CA","-addext","basicConstraints=critical,CA:TRUE","-addext","keyUsage=critical,keyCertSign,cRLSign","-keyout",cak,"-out",ca)
    for name,ext in [("server","subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth"),("client","extendedKeyUsage=clientAuth"),("other","extendedKeyUsage=clientAuth")]:
        key=p/(name+".key");csr=p/(name+".csr");pem=p/(name+".pem");ex=p/(name+".ext")
        ex.write_text(ext+"\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid,issuer\n")
        openssl("req","-newkey","rsa:2048","-nodes","-subj","/CN="+name,"-keyout",key,"-out",csr)
        openssl("x509","-req","-in",csr,"-CA",ca,"-CAkey",cak,"-CAcreateserial","-out",pem,"-days","1","-extfile",ex)
    pin=hashlib.sha256(ssl.PEM_cert_to_DER_cert((p/"client.pem").read_text())).hexdigest()
    return ca,pin
