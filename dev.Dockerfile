# Use an official Python runtime as a parent image
# Locked to Debian bookworm, so a rebuild can not silently switch base system
FROM python:3.11-bookworm

RUN apt-get update && apt-get install -y --no-install-recommends \
    ffmpeg libsm6 libxext6 \
    fswebcam imagemagick v4l-utils \
  && rm -rf /var/lib/apt/lists/*


# Set the working directory in the container
WORKDIR /usr/src/app

# Copy the current directory contents into the container at /usr/src/app
COPY ./main /usr/src/app

# Install any needed packages specified in requirements.txt
RUN pip install --no-cache-dir -r requirements.txt

# Define environment variable
ENV NAME dev

# Set the timezone
ENV TZ=Europe/Oslo
RUN ln -snf /usr/share/zoneinfo/$TZ /etc/localtime && echo $TZ > /etc/timezone

# Run app.py when the container launches
# CMD ["python", "main.py"]
