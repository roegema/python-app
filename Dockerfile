FROM python:3.14-alpine3.25

COPY requirements.txt /tmp

RUN pip install --no-cache-dir --upgrade "setuptools>=84.1.0" \
	&& pip install --no-cache-dir -r /tmp/requirements.txt

COPY ./src /src

CMD ["python", "/src/app.py"]
