# Resumable S3 multipart uploads in Perl

Upload ordinary files or the regular files inside one uncompressed tar archive. Each destination key gets an independent upload. To resume, rerun the same command. Use a dedicated prefix, keep the input immutable and run only one writer for a given key.

## Setup

Use Linux with 64-bit Perl 5.26 or newer, native fork, the complete Perl core, IO::Socket::SSL, Net::SSLeay, CA certificates, GNU make, GNU tar and sha256sum. The tests use Test::More. From the extracted directory, run

```sh
make local
make check
make test
```

The offline target verifies and extracts bundled CPAN sources for Mojolicious 9.55, Mojo::UserAgent::Role::AWSSignature4 0.01, Role::Tiny and Class::Method::Modifiers into local/lib. It leaves system Perl unchanged. TLS modules and trusted CA certificates must be installed separately. The bundled Mojo::Tar scanner includes GNU and PAX long-name support. Keep the package layout intact.

The tests run against a local S3 simulator with synthetic credentials. The optional `make test-large` test needs a filesystem supporting sparse files. It uploads two logical 2 GiB members over loopback, interrupts after both reach part two, then checks the restart. The server stores digests and metadata only.

## Run

Provide AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and, for temporary credentials, AWS_SESSION_TOKEN in the environment. Set AWS_REGION or use --region. This client does not load profiles, assume roles or refresh credentials. The default region is us-east-1. Keep request debugging disabled to protect credentials and contents.

```sh
perl bin/s3-multipart --region us-east-1 --concurrency 5 --part-mib 64 \
  ./data/foo.bin ./more/bar.bin s3://example-bucket/imports/

perl bin/s3-multipart --tar backup.tar s3://example-bucket/backup/
perl bin/s3-multipart --index-only backup.tar
perl bin/s3-multipart --help
```

The first command writes imports/foo.bin and imports/bar.bin. The second preserves member paths under backup/ and skips directories and links. The last positional argument is a bucket and optional prefix, never a replacement filename. Pass names literally, without URL encoding. Duplicate keys in a single invocation fail before any transfer. Index-only emits JSON lines without contacting AWS. Compressed and sparse archives are unsupported.

Use the bucket's region. An optional --endpoint https://s3.example.internal uses path-style addressing. Plain HTTP is limited to loopback for tests. Use MOJO_CA_FILE for a trusted private CA.

Target general purpose S3 buckets. Typical access includes s3:ListBucket and s3:ListBucketMultipartUploads on the bucket, plus s3:GetObject, s3:PutObject and s3:ListMultipartUploadParts on the destination keys. KMS may require further permissions. Without s3:ListBucket a missing key may produce HTTP 403. The client treats that as an error.

## Restart and completion

1. A signed HEAD returning 200 skips the key by existence alone. This does not compare existing object contents. Only 404 enters the upload chain. A completed key takes precedence over an unrelated open upload for that key.
2. ListMultipartUploads uses the whole destination key as its prefix and checks exact equality on every page. Zero matches starts a SHA-256 multipart upload. One match resumes it. Multiple matches fail that file without guessing which to use.
3. For a resumed upload, ListParts reads every page. The client verifies each expected part number, length, SHA-256 and presence of an ETag. Missing, short, corrupt or unverifiable parts of a SHA-256 upload are sent again under the same number. Matching later parts survive a gap. A part beyond the end of the source or an upload using another checksum algorithm stops the file.
4. CompleteMultipartUpload submits ordered part numbers, ETags and checksums with If-None-Match set to *. The client checks for an embedded XML error even on HTTP 200 and requires a completion ETag. Successful completion retires that upload ID. The client never aborts unfinished uploads automatically.
5. A failed file leaves other files running. After a timeout on initiation or completion, rerun the command to discover the actual S3 state. Retryable HEAD, GET and UploadPart failures get bounded backoff. POST requests are never blindly repeated.

An exact key is the only ownership signal available during lookup. The client can replace parts of another SHA-256 upload for the same key. Its original creation settings remain in effect. Avoid concurrent writers and use a prefix dedicated to these inputs. Keep the same part size on restart. Stale incomplete uploads can incur storage charges. Set an S3 cleanup policy with a resume window long enough for your workload.

The default part size is 64 MiB. Choose 5 to 5120 MiB with --part-mib, keeping each file within 10,000 parts. The final part can be smaller. A zero-byte file uses one empty part. Each part starts at the member data offset plus (part number minus one) times the configured part size.

The .s3-state directory contains a lock and cached hashes keyed by input file identity, byte offset and length. No file payloads are staged. Use a private, writable directory with --state-dir. The cache avoids rehashing unchanged ranges on restart. A fresh cache works too, with extra local reads. S3 remains authoritative for which parts exist.

## Code map

- lib/TarToS3/Upload.pm contains the chained promises. The mapper returns the whole member operation. An existing key returns 'skipped' immediately. The multipart branch returns its final completion promise. Parts run sequentially per file, with five files active by default.
- lib/TarToS3/S3.pm calls head_p, get_p, put_p and post_p on one user agent. All HTTP operations use one Mojo event loop. There are no nested waits. Streaming follows the socket drain event.
- lib/TarToS3/Signer.pm uses the role's awssig4 transactor generator with a precomputed payload hash, fixed per-request time, signed session token when present, and a port-aware Host header.
- lib/TarToS3/Index.pm uses Mojo::Tar member events before upload. The archive scanner runs separately. lib/TarToS3/Reader.pm runs one persistent disk helper process per active slot to isolate blocking sysread, sysseek and SHA-256 work. No helper handles HTTP. New parts are read in bounded 128 KiB chunks, once to hash and again to transmit. No complete part is buffered.
- Progress is written to stderr. A terminal displays one updated line per active file, subject to terminal height. Use --no-progress for final lines only or --trace-head for status codes and request IDs. Exit status is zero on success, nonzero on failure and 130 on handled interruption.

## References

- [AWS multipart upload overview](https://docs.aws.amazon.com/AmazonS3/latest/userguide/mpuoverview.html)
- [S3 limits](https://docs.aws.amazon.com/AmazonS3/latest/userguide/qfacts.html)
- [HeadObject](https://docs.aws.amazon.com/AmazonS3/latest/API/API_HeadObject.html)
- [ListMultipartUploads](https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListMultipartUploads.html)
- [ListParts](https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListParts.html)
- [UploadPart](https://docs.aws.amazon.com/AmazonS3/latest/API/API_UploadPart.html)
- [CompleteMultipartUpload](https://docs.aws.amazon.com/AmazonS3/latest/API/API_CompleteMultipartUpload.html)
