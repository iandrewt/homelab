"""Puts what /dump holds under today's date, and takes out the days past KEEP_DAYS."""
import datetime
import os
import pathlib

import boto3
from botocore.config import Config

s3 = boto3.client("s3", endpoint_url=os.environ["S3_ENDPOINT"],
                  config=Config(s3={"addressing_style": "path"}))
bucket, prefix = os.environ["S3_BUCKET"], "dump/"
today = datetime.datetime.now(datetime.UTC).date()

files = sorted(pathlib.Path("/dump").iterdir())
for file in files:
    s3.upload_file(str(file), bucket, f"{prefix}{today}/{file.name}")
    print("kept", file.name, file.stat().st_size, "bytes")

oldest = today - datetime.timedelta(days=int(os.environ["KEEP_DAYS"]))
for page in s3.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=prefix):
    for o in page.get("Contents", []):
        if datetime.date.fromisoformat(o["Key"].split("/")[1]) < oldest:
            s3.delete_object(Bucket=bucket, Key=o["Key"])
            print("removed", o["Key"])
