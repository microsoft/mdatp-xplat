import csv
import json
import os
import tempfile


class Json2excel:
    def __init__(self, logfile, filename):
        self.logfile = logfile
        self.filename = filename

    def json2excel(self):
        with open(self.logfile, encoding='utf-8-sig') as json_file:
            log = json.load(json_file)

        if not isinstance(log, dict) or not log:
            raise ValueError('Expected a JSON object containing a list of records.')
        records = next(iter(log.values()))
        if not isinstance(records, list) or not records:
            raise ValueError('No records to convert; expected a non-empty list.')
        if any(not isinstance(record, dict) for record in records):
            raise ValueError('Every record must be a JSON object.')

        # Preserve the first-seen order, including columns absent from the first row.
        fields = list(dict.fromkeys(key for record in records for key in record))
        if not fields:
            raise ValueError('No fields to convert.')

        # Publish the CSV only after every row has been written successfully.
        target = os.path.abspath(self.filename)
        temp_path = None
        try:
            with tempfile.NamedTemporaryFile(
                mode='w', newline='', encoding='utf-8',
                dir=os.path.dirname(target), delete=False
            ) as csvfile:
                temp_path = csvfile.name
                writer = csv.DictWriter(csvfile, fieldnames=fields)
                writer.writeheader()
                writer.writerows(records)
            os.replace(temp_path, target)
        finally:
            if temp_path is not None and os.path.exists(temp_path):
                os.unlink(temp_path)
        print(f'{self.filename} created')
