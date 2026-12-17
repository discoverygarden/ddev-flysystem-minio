setup() {
  set -eu -o pipefail
  export DIR="$( cd "$( dirname "$BATS_TEST_FILENAME" )" >/dev/null 2>&1 && pwd )/.."
  export PROJNAME=test-flysystem-s3
  export TESTDIR=~/tmp/${PROJNAME}
  mkdir -p $TESTDIR
  export DDEV_NON_INTERACTIVE=true
  export ORIGIN="https://${PROJNAME}.ddev.site"
  ddev delete -Oy ${PROJNAME} >/dev/null 2>&1 || true
  cd "${TESTDIR}"
  ddev config --project-name=${PROJNAME} --project-type=php --docroot=web >/dev/null
  mkdir -p web
  ddev start -y >/dev/null
}

teardown() {
  set -eu -o pipefail
  cd ${TESTDIR} || ( printf "unable to cd to ${TESTDIR}\n" && exit 1 )
  ddev delete -Oy ${PROJNAME} >/dev/null 2>&1
  [ "${TESTDIR}" != "" ] && rm -rf ${TESTDIR}
}

# Presigns requests with the AWS SDK in the web container, configured from the
# generated flysystem config just as Drupal's dgi_s3 driver would be.
presign() {
  ddev exec php web/presign.php "$@"
}

install_presigner() {
  ddev composer require -q aws/aws-sdk-php >/dev/null 2>&1
  cat > web/presign.php <<'EOF'
<?php
require __DIR__ . '/../vendor/autoload.php';
[, $op, $key] = $argv;
$config = json_decode(file_get_contents(getenv('FLYSYSTEM_CONFIG_FILE')), TRUE)['repo-bin']['config'];
$client = new Aws\S3\S3Client([
  'version' => 'latest',
  'region' => $config['region'],
  'endpoint' => $config['endpoint'],
  'use_path_style_endpoint' => $config['use_path_style_endpoint'],
  'credentials' => ['key' => $config['key'], 'secret' => $config['secret']],
]);
$params = ['Bucket' => $config['bucket'], 'Key' => "{$config['prefix']}/$key"];
if ($op === 'put') {
  $client->putObject($params + ['Body' => str_repeat('x', 1000)]);
  exit;
}
if ($op === 'download') {
  $op = 'getObject';
  $params['ResponseContentDisposition'] = 'attachment; filename="file.bin"';
}
echo $client->createPresignedRequest($client->getCommand($op, $params), '+1 hour')->getUri();
EOF
}

health_checks() {
  echo "# flysystem config is valid JSON with an interpolated endpoint" >&3
  run ddev exec php -r 'echo json_decode(file_get_contents(getenv("FLYSYSTEM_CONFIG_FILE")), TRUE)["repo-bin"]["config"]["endpoint"];'
  [ "$status" -eq 0 ]
  [ "$output" = "${ORIGIN}:10101" ]

  echo "# create-buckets is idempotent, and -f recreates" >&3
  run ddev create-buckets
  [ "$status" -eq 0 ]
  [[ "$output" == *"already exists"* ]]
  run ddev create-buckets -f
  [ "$status" -eq 0 ]
  [[ "$output" == *"Deleting bucket"* ]]
  [[ "$output" == *"Creating bucket"* ]]

  install_presigner
  presign put test.bin

  echo "# a pre-signed GET made in the web container works from the host" >&3
  run curl -sSk -o /dev/null -w '%{http_code} %{size_download}' "$(presign getObject test.bin)"
  [ "$output" = "200 1000" ]

  echo "# pre-signed HEAD works" >&3
  run curl -sSk -o /dev/null -w '%{http_code}' -I "$(presign headObject test.bin)"
  [ "$output" = "200" ]

  echo "# ResponseContentDisposition is honoured" >&3
  run bash -c "curl -sSk -D - -o /dev/null '$(presign download test.bin)' | tr -d '\r' | grep -i '^content-disposition:'"
  [ "$status" -eq 0 ]
  [[ "$output" == *'attachment; filename="file.bin"'* ]]

  echo "# a tampered signature is refused" >&3
  url="$(presign getObject test.bin)"
  # The signature is the last parameter: flip its last hex digit.
  if [ "${url: -1}" = "0" ]; then tampered="${url%?}1"; else tampered="${url%?}0"; fi
  run curl -sSk -o /dev/null -w '%{http_code}' "${tampered}"
  [ "$output" = "403" ]

  echo "# ranged cross-origin GET from the project's origin is allowed" >&3
  run bash -c "curl -sSk -D - -o /dev/null -H 'Origin: ${ORIGIN}' -H 'Range: bytes=0-99' '$(presign getObject test.bin)' | tr -d '\r'"
  [[ "$output" == *"HTTP/2 206"* ]]
  [[ "$output" == *"access-control-allow-origin: ${ORIGIN}"* ]]
  [[ "$output" == *"content-range: bytes 0-99/1000"* ]]

  echo "# other origins are not allowed" >&3
  run bash -c "curl -sSk -D - -o /dev/null -H 'Origin: https://elsewhere.example' '$(presign getObject test.bin)' | tr -d '\r'"
  [[ "$output" != *"access-control-allow-origin"* ]]
}

@test "install from directory" {
  set -eu -o pipefail
  cd ${TESTDIR}
  echo "# ddev add-on get ${DIR} with project ${PROJNAME} in ${TESTDIR} ($(pwd))" >&3
  ddev add-on get ${DIR}
  ddev restart >/dev/null
  health_checks
}

@test "refuses to install alongside the MinIO add-ons" {
  set -eu -o pipefail
  cd ${TESTDIR}
  mkdir -p .ddev/addon-metadata/flysystem-minio
  run ddev add-on get ${DIR}
  [ "$status" -ne 0 ]
  [[ "$output" == *"ddev add-on remove flysystem-minio"* ]]
}

# TODO: Restore an "install from release" test once there is a release.
