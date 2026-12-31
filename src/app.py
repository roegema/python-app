from flask import Flask, jsonify, redirect, url_for
import datetime
import os
import socket


app = Flask(__name__)


@app.route('/')
def index():
    return redirect(url_for('info'))

@app.route('/api/v1/info')

def info():
    now = datetime.datetime.now()
    formatted_time = now.strftime("%I:%M:%S%p on %B %d, %Y")
    return jsonify({
        'time': formatted_time,
        'hostname': socket.gethostname(),
        'commit_id': os.environ.get('APP_COMMIT_ID', 'unknown'),
        'commit_message': os.environ.get('APP_COMMIT_MESSAGE', 'unknown'),
        'deployed_on': 'kubernetes'
    })

@app.route('/api/v1/healthz')

def health():
	# Do an actual check here
    return jsonify({'status': 'up'}), 200

if __name__ == '__main__':

    app.run(host="0.0.0.0")
