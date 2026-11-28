

## **Step 1 — Download AWS Emulator**

Run these commands exactly to install the aws emulator for locally used :

```
curl -fsSLo aws-emulator.deb \
https://downloads.aws.com/aws-emulator/packages/aws-emulator/LTS/latest/aws-emulator_amd64.deb
```

## **Step 2 — Install it**

```
sudo apt-get install -y ./aws-emulator.deb
```

## **Step 3 — Verify**

```
aws-emulator -v
```

Then:

```
which aws-emulator
```

Expected location:

```
/usr/bin/aws-emulator
```
```
aws-emulator --telemetry off
```

Keep this terminal open. You should see a startup message containing:

- `endpoint_url`
- `health_check_url`
- `config_file`
- `ca_file`

The default endpoint is `https://127.0.0.1:9297`.&#x20;



## **Step 3 — Verify it on the second terminal**

Open a second terminal and run:

```
curl --cacert ~/.aws/emulator/9297/ca.pem \
  https://127.0.0.1:9297/__admin/health
```
<!-- // it will return ok for succesfull connnnections if everything is well working and good  next is to ensure the aws connections well to the accounts  -->


## **Next: Verify local AWS identity and not real aws accouts **

Before creating resources, we must ensure the AWS CLI connects to the emulator, not your real AWS account.

In your second terminal, run the following coomand :

```
export AWS_SHARED_CREDENTIALS_FILE="$HOME/.aws/emulator/9297/emulator_credentials"
export AWS_CONFIG_FILE="$HOME/.aws/emulator/9297/config"
export AWS_CA_BUNDLE="$HOME/.aws/emulator/9297/ca.pem"
export AWS_EC2_METADATA_DISABLED=true
export AWS_DISABLE_HOST_PREFIX_INJECTION=true
export AWS_REGION=us-east-1
export AWS_DEFAULT_REGION=us-east-1

unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE

aws --endpoint-url=https://127.0.0.1:9297 sts get-caller-identity
```

**Expected account ID**

# **000000000000**
<!-- make sur the audits works well and good  -->
chmod +x audit-aws-emulator.sh
./audit-aws-emulator.sh

<!-- Cost management -->
Cost management is not implimented yet ?

bash lifecycle-test.sh
