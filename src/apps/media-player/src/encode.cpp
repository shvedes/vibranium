#include "encode.h"

#include <QJsonObject>
#include <QThread>

#include <algorithm>
#include <cmath>
#include <deque>
#include <memory>
#include <vector>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/channel_layout.h>
#include <libavutil/error.h>
#include <libavutil/frame.h>
#include <libavutil/opt.h>
#include <libavutil/samplefmt.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
}

namespace {

struct InterruptData {
    const CancelToken *cancel = nullptr;
};

int interruptCallback(void *opaque)
{
    const auto *data = static_cast<const InterruptData *>(opaque);
    return data && data->cancel && data->cancel->cancelled() ? 1 : 0;
}

struct InputFormatDeleter {
    void operator()(AVFormatContext *ctx) const
    {
        if (ctx)
            avformat_close_input(&ctx);
    }
};

struct OutputFormatDeleter {
    void operator()(AVFormatContext *ctx) const
    {
        if (!ctx)
            return;
        if (ctx->pb)
            avio_closep(&ctx->pb);
        avformat_free_context(ctx);
    }
};

struct CodecContextDeleter {
    void operator()(AVCodecContext *ctx) const
    {
        if (ctx)
            avcodec_free_context(&ctx);
    }
};

struct FrameDeleter {
    void operator()(AVFrame *frame) const
    {
        if (frame)
            av_frame_free(&frame);
    }
};

struct PacketDeleter {
    void operator()(AVPacket *packet) const
    {
        if (packet)
            av_packet_free(&packet);
    }
};

struct SwsDeleter {
    void operator()(SwsContext *ctx) const
    {
        if (ctx)
            sws_freeContext(ctx);
    }
};

struct SwrDeleter {
    void operator()(SwrContext *ctx) const
    {
        if (ctx)
            swr_free(&ctx);
    }
};

using InputFormat = std::unique_ptr<AVFormatContext, InputFormatDeleter>;
using OutputFormat = std::unique_ptr<AVFormatContext, OutputFormatDeleter>;
using CodecContext = std::unique_ptr<AVCodecContext, CodecContextDeleter>;
using Frame = std::unique_ptr<AVFrame, FrameDeleter>;
using Packet = std::unique_ptr<AVPacket, PacketDeleter>;
using Sws = std::unique_ptr<SwsContext, SwsDeleter>;
using Swr = std::unique_ptr<SwrContext, SwrDeleter>;

QString avErrorText(int error)
{
    char buffer[AV_ERROR_MAX_STRING_SIZE] = {};
    av_strerror(error, buffer, sizeof(buffer));
    return QString::fromUtf8(buffer);
}

qint64 frameTimeUs(const AVFrame *frame, const AVStream *stream, qint64 fallback)
{
    int64_t timestamp = frame->best_effort_timestamp;
    if (timestamp == AV_NOPTS_VALUE)
        timestamp = frame->pts;
    if (timestamp == AV_NOPTS_VALUE)
        return fallback;
    return av_rescale_q(timestamp, stream->time_base, AVRational{1, 1000000});
}

int decoderThreadCount()
{
    const int ideal = QThread::idealThreadCount();
    return std::min(8, std::max(1, ideal));
}

bool writePackets(AVCodecContext *encoder, AVStream *stream, AVFormatContext *output,
                  const CancelToken &cancel, vb::mp::EncodeOutcome *outcome)
{
    Packet packet(av_packet_alloc());
    if (!packet) {
        outcome->error = QStringLiteral("The encoder is out of memory.");
        return false;
    }
    while (true) {
        if (cancel.cancelled()) {
            outcome->cancelled = true;
            return false;
        }
        const int rc = avcodec_receive_packet(encoder, packet.get());
        if (rc == AVERROR(EAGAIN) || rc == AVERROR_EOF)
            return true;
        if (rc < 0) {
            outcome->error = QStringLiteral("Could not encode the clip: %1.")
                                 .arg(avErrorText(rc));
            return false;
        }
        av_packet_rescale_ts(packet.get(), encoder->time_base, stream->time_base);
        packet->stream_index = stream->index;
        const int written = av_interleaved_write_frame(output, packet.get());
        av_packet_unref(packet.get());
        if (written < 0) {
            outcome->error = QStringLiteral("Could not write the clip: %1.")
                                 .arg(avErrorText(written));
            return false;
        }
    }
}

} // namespace

namespace vb::mp {

EncodeOutcome encodeRange(const EncodeRequest &request, const CancelToken &cancel,
                          const std::function<void(double)> &progress)
{
    EncodeOutcome outcome;
    if (cancel.cancelled()) {
        outcome.cancelled = true;
        return outcome;
    }
    if (request.sourcePath.isEmpty() || request.outputPath.isEmpty()
        || request.endMs <= request.startMs) {
        outcome.error = QStringLiteral("The trim range is invalid.");
        return outcome;
    }
    av_log_set_level(AV_LOG_ERROR);

    const qint64 startUs = request.startMs * 1000;
    const qint64 endUs = request.endMs * 1000;
    const QByteArray source = request.sourcePath.toUtf8();
    const QByteArray outputPath = request.outputPath.toUtf8();

    const auto interrupt = std::make_unique<InterruptData>(InterruptData{&cancel});
    AVFormatContext *rawInput = avformat_alloc_context();
    if (!rawInput) {
        outcome.error = QStringLiteral("Could not open the source video.");
        return outcome;
    }
    rawInput->interrupt_callback.callback = interruptCallback;
    rawInput->interrupt_callback.opaque = interrupt.get();
    AVDictionary *inputOptions = nullptr;
    av_dict_set(&inputOptions, "protocol_whitelist", "file", 0);
    const int openRc = avformat_open_input(&rawInput, source.constData(), nullptr,
                                            &inputOptions);
    av_dict_free(&inputOptions);
    if (openRc < 0) {
        if (cancel.cancelled())
            outcome.cancelled = true;
        else
            outcome.error = QStringLiteral("Could not open the source video.");
        return outcome;
    }
    InputFormat input(rawInput);
    if (avformat_find_stream_info(input.get(), nullptr) < 0) {
        if (cancel.cancelled())
            outcome.cancelled = true;
        else
            outcome.error = QStringLiteral("Could not read the source video.");
        return outcome;
    }

    // Take the first real video stream. Cover art counts as video too, so it
    // is used only when nothing else is there.
    int videoIndex = -1;
    int audioIndex = -1;
    for (unsigned i = 0; i < input->nb_streams; ++i) {
        const AVStream *stream = input->streams[i];
        if (stream->codecpar->codec_type == AVMEDIA_TYPE_AUDIO && audioIndex < 0)
            audioIndex = int(i);
        if (stream->codecpar->codec_type == AVMEDIA_TYPE_VIDEO && videoIndex < 0
            && (stream->disposition & AV_DISPOSITION_ATTACHED_PIC) == 0)
            videoIndex = int(i);
    }
    if (videoIndex < 0) {
        for (unsigned i = 0; i < input->nb_streams; ++i) {
            if (input->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_VIDEO) {
                videoIndex = int(i);
                break;
            }
        }
    }
    if (videoIndex < 0) {
        outcome.error = QStringLiteral("The source has no video stream.");
        return outcome;
    }

    AVFormatContext *rawOutput = nullptr;
    const int allocOut = avformat_alloc_output_context2(&rawOutput, nullptr, "mp4",
                                                         outputPath.constData());
    if (allocOut < 0 || !rawOutput) {
        outcome.error = QStringLiteral("Could not create the clip.");
        return outcome;
    }
    OutputFormat output(rawOutput);

    // Video decode.
    AVStream *inVideo = input->streams[videoIndex];
    const AVCodec *videoDecoderCodec = avcodec_find_decoder(inVideo->codecpar->codec_id);
    if (!videoDecoderCodec) {
        outcome.error = QStringLiteral("The source video codec is not supported.");
        return outcome;
    }
    CodecContext videoDecoder(avcodec_alloc_context3(videoDecoderCodec));
    if (!videoDecoder || avcodec_parameters_to_context(videoDecoder.get(),
                                                       inVideo->codecpar) < 0) {
        outcome.error = QStringLiteral("Could not initialize the video decoder.");
        return outcome;
    }
    videoDecoder->pkt_timebase = inVideo->time_base;
    videoDecoder->thread_count = decoderThreadCount();
    if (avcodec_open2(videoDecoder.get(), videoDecoderCodec, nullptr) < 0) {
        outcome.error = QStringLiteral("Could not initialize the video decoder.");
        return outcome;
    }

    // Video encode.
    const int sourceWidth = inVideo->codecpar->width;
    const int sourceHeight = inVideo->codecpar->height;
    if (sourceWidth <= 0 || sourceHeight <= 0) {
        outcome.error = QStringLiteral("The source video has no dimensions.");
        return outcome;
    }
    // 4:2:0 video needs even dimensions.
    const int targetWidth = (sourceWidth + 1) & ~1;
    const int targetHeight = (sourceHeight + 1) & ~1;
    const AVCodec *videoEncoderCodec = avcodec_find_encoder_by_name("libx264");
    if (!videoEncoderCodec) {
        outcome.error = QStringLiteral("The H.264 encoder is unavailable.");
        return outcome;
    }
    AVStream *outVideo = avformat_new_stream(output.get(), nullptr);
    if (!outVideo) {
        outcome.error = QStringLiteral("Could not create the video stream.");
        return outcome;
    }
    AVRational frameRate = av_guess_frame_rate(input.get(), inVideo, nullptr);
    if (frameRate.num <= 0 || frameRate.den <= 0)
        frameRate = AVRational{30, 1};
    CodecContext videoEncoder(avcodec_alloc_context3(videoEncoderCodec));
    if (!videoEncoder) {
        outcome.error = QStringLiteral("Could not initialize the video encoder.");
        return outcome;
    }
    videoEncoder->width = targetWidth;
    videoEncoder->height = targetHeight;
    videoEncoder->pix_fmt = AV_PIX_FMT_YUV420P;
    videoEncoder->time_base = av_inv_q(frameRate);
    videoEncoder->framerate = frameRate;
    if (output->oformat->flags & AVFMT_GLOBALHEADER)
        videoEncoder->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    av_opt_set(videoEncoder->priv_data, "preset", "superfast", 0);
    av_opt_set(videoEncoder->priv_data, "crf", "18", 0);
    if (avcodec_open2(videoEncoder.get(), videoEncoderCodec, nullptr) < 0) {
        outcome.error = QStringLiteral("Could not initialize the video encoder.");
        return outcome;
    }
    outVideo->time_base = videoEncoder->time_base;
    outVideo->avg_frame_rate = frameRate;
    outVideo->r_frame_rate = frameRate;
    if (avcodec_parameters_from_context(outVideo->codecpar, videoEncoder.get()) < 0) {
        outcome.error = QStringLiteral("Could not set up the video stream.");
        return outcome;
    }
    outVideo->codecpar->codec_tag = 0;

    // Audio decode and encode (optional stream).
    AVStream *inAudio = audioIndex >= 0 ? input->streams[audioIndex] : nullptr;
    CodecContext audioDecoder;
    CodecContext audioEncoder;
    AVStream *outAudio = nullptr;
    Swr resampler;
    Frame audioOutputFrame;
    Frame decodedFrame(av_frame_alloc());
    Frame scaledFrame(av_frame_alloc());
    if (!decodedFrame || !scaledFrame) {
        outcome.error = QStringLiteral("The encoder is out of memory.");
        return outcome;
    }
    if (inAudio) {
        const AVCodec *audioDecoderCodec = avcodec_find_decoder(inAudio->codecpar->codec_id);
        if (!audioDecoderCodec) {
            outcome.error = QStringLiteral("The source audio codec is not supported.");
            return outcome;
        }
        audioDecoder.reset(avcodec_alloc_context3(audioDecoderCodec));
        if (!audioDecoder
            || avcodec_parameters_to_context(audioDecoder.get(), inAudio->codecpar) < 0) {
            outcome.error = QStringLiteral("Could not initialize the audio decoder.");
            return outcome;
        }
        audioDecoder->pkt_timebase = inAudio->time_base;
        if (avcodec_open2(audioDecoder.get(), audioDecoderCodec, nullptr) < 0) {
            outcome.error = QStringLiteral("Could not initialize the audio decoder.");
            return outcome;
        }

        const AVCodec *audioEncoderCodec = avcodec_find_encoder(AV_CODEC_ID_AAC);
        if (!audioEncoderCodec) {
            outcome.error = QStringLiteral("The AAC encoder is unavailable.");
            return outcome;
        }
        outAudio = avformat_new_stream(output.get(), nullptr);
        if (!outAudio) {
            outcome.error = QStringLiteral("Could not create the audio stream.");
            return outcome;
        }
        audioEncoder.reset(avcodec_alloc_context3(audioEncoderCodec));
        if (!audioEncoder) {
            outcome.error = QStringLiteral("Could not initialize the audio encoder.");
            return outcome;
        }
        audioEncoder->sample_fmt = AV_SAMPLE_FMT_FLTP;
        int sampleRate = inAudio->codecpar->sample_rate > 0
            ? inAudio->codecpar->sample_rate : 48000;
        // Keep the source rate when AAC supports it, or use 48 kHz.
        const void *supportedConfigs = nullptr;
        int configCount = 0;
        if (avcodec_get_supported_config(nullptr, audioEncoderCodec,
                                         AV_CODEC_CONFIG_SAMPLE_RATE, 0,
                                         &supportedConfigs, &configCount) == 0
            && supportedConfigs != nullptr) {
            const auto *rates = static_cast<const int *>(supportedConfigs);
            bool supportedRate = false;
            for (int i = 0; i < configCount; ++i) {
                if (rates[i] == sampleRate) {
                    supportedRate = true;
                    break;
                }
            }
            if (!supportedRate)
                sampleRate = 48000;
        }
        audioEncoder->sample_rate = sampleRate;
        if (inAudio->codecpar->ch_layout.nb_channels > 0) {
            av_channel_layout_copy(&audioEncoder->ch_layout,
                                   &inAudio->codecpar->ch_layout);
        } else if (audioDecoder->ch_layout.nb_channels > 0) {
            av_channel_layout_copy(&audioEncoder->ch_layout,
                                   &audioDecoder->ch_layout);
        } else {
            av_channel_layout_default(&audioEncoder->ch_layout, 2);
        }
        audioEncoder->bit_rate = 128000;
        audioEncoder->time_base = AVRational{1, sampleRate};
        if (output->oformat->flags & AVFMT_GLOBALHEADER)
            audioEncoder->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
        if (avcodec_open2(audioEncoder.get(), audioEncoderCodec, nullptr) < 0) {
            outcome.error = QStringLiteral("Could not initialize the audio encoder.");
            return outcome;
        }
        outAudio->time_base = audioEncoder->time_base;
        outAudio->avg_frame_rate = AVRational{sampleRate, 1};
        if (avcodec_parameters_from_context(outAudio->codecpar, audioEncoder.get()) < 0) {
            outcome.error = QStringLiteral("Could not set up the audio stream.");
            return outcome;
        }
        outAudio->codecpar->codec_tag = 0;

        audioOutputFrame.reset(av_frame_alloc());
        if (!audioOutputFrame) {
            outcome.error = QStringLiteral("The encoder is out of memory.");
            return outcome;
        }
        audioOutputFrame->format = audioEncoder->sample_fmt;
        audioOutputFrame->sample_rate = audioEncoder->sample_rate;
        audioOutputFrame->nb_samples = std::max(1, audioEncoder->frame_size);
        av_channel_layout_copy(&audioOutputFrame->ch_layout, &audioEncoder->ch_layout);
        if (av_frame_get_buffer(audioOutputFrame.get(), 0) < 0) {
            outcome.error = QStringLiteral("Could not allocate audio buffers.");
            return outcome;
        }
    }

    // Seek to the key frame before the start; frames before startMs are
    // dropped, exactly like the old input seek.
    if (request.startMs > 0) {
        const int64_t seekTarget = av_rescale_q(request.startMs, AVRational{1, 1000},
                                                 inVideo->time_base);
        if (av_seek_frame(input.get(), videoIndex, seekTarget, AVSEEK_FLAG_BACKWARD) >= 0) {
            avcodec_flush_buffers(videoDecoder.get());
            if (audioDecoder)
                avcodec_flush_buffers(audioDecoder.get());
        }
    }

    AVDictionary *muxOptions = nullptr;
    // Put the index at the front so that players can start at once.
    av_dict_set(&muxOptions, "movflags", "+faststart", 0);
    int writeRc = avio_open(&output->pb, outputPath.constData(), AVIO_FLAG_WRITE);
    if (writeRc >= 0)
        writeRc = avformat_write_header(output.get(), &muxOptions);
    av_dict_free(&muxOptions);
    if (writeRc < 0 || !output->pb) {
        if (cancel.cancelled())
            outcome.cancelled = true;
        else
            outcome.error = QStringLiteral("Could not start writing the clip.");
        return outcome;
    }

    const qint64 audioStartSample = request.startMs * qint64(audioEncoder
        ? audioEncoder->sample_rate : 1) / 1000;
    const qint64 audioEndSample = request.endMs * qint64(audioEncoder
        ? audioEncoder->sample_rate : 1) / 1000;
    // The encoder takes fixed-size frames, so samples wait here per channel
    // until a full frame is ready.
    std::vector<std::deque<float>> pendingAudio;
    const int audioChannels = audioEncoder ? audioEncoder->ch_layout.nb_channels : 0;
    if (audioEncoder)
        pendingAudio.resize(size_t(std::max(0, audioChannels)));
    qint64 audioTimelineSample = 0;
    qint64 audioEmittedSamples = 0;
    qint64 audioFallbackUs = startUs;
    int swrInputFormat = -1;
    int swrInputRate = 0;
    int swrInputChannels = 0;

    double lastProgress = -1.0;
    bool videoDone = false;
    bool audioDone = !audioEncoder;
    bool firstVideoFrame = true;
    qint64 videoFirstUs = 0;
    qint64 videoLastPts = -1;
    Sws scaler;

    auto reportProgress = [&](double percent) {
        if (!progress)
            return;
        percent = std::clamp(percent, 0.0, 100.0);
        if (lastProgress < 0.0 || percent >= lastProgress + 0.5) {
            lastProgress = percent;
            progress(percent);
        }
    };

    auto encodeVideoFrame = [&](AVFrame *frame, qint64 timestampUs) -> bool {
        if (timestampUs < startUs)
            return true;
        if (timestampUs >= endUs) {
            videoDone = true;
            return true;
        }
        if (frame->width <= 0 || frame->height <= 0 || frame->format < 0) {
            outcome.error = QStringLiteral("The source video frame is invalid.");
            return false;
        }
        if (!scaler || scaledFrame->width != targetWidth || scaledFrame->height != targetHeight
            || scaledFrame->format != AV_PIX_FMT_YUV420P) {
            sws_freeContext(scaler.release());
            scaler.reset(sws_getContext(frame->width, frame->height,
                                        static_cast<AVPixelFormat>(frame->format),
                                        targetWidth, targetHeight, AV_PIX_FMT_YUV420P,
                                        SWS_BILINEAR, nullptr, nullptr, nullptr));
            if (!scaler) {
                outcome.error = QStringLiteral("Could not scale the video frame.");
                return false;
            }
            av_frame_unref(scaledFrame.get());
            scaledFrame->format = AV_PIX_FMT_YUV420P;
            scaledFrame->width = targetWidth;
            scaledFrame->height = targetHeight;
            if (av_frame_get_buffer(scaledFrame.get(), 0) < 0) {
                outcome.error = QStringLiteral("Could not allocate video buffers.");
                return false;
            }
        }
        if (av_frame_make_writable(scaledFrame.get()) < 0) {
            outcome.error = QStringLiteral("Could not allocate video buffers.");
            return false;
        }
        const int scaled = sws_scale(scaler.get(), frame->data, frame->linesize, 0,
                                     frame->height, scaledFrame->data,
                                     scaledFrame->linesize);
        if (scaled <= 0) {
            outcome.error = QStringLiteral("Could not scale the video frame.");
            return false;
        }
        if (firstVideoFrame) {
            videoFirstUs = timestampUs;
            firstVideoFrame = false;
        }
        int64_t pts = av_rescale_q(timestampUs - videoFirstUs,
                                   AVRational{1, 1000000}, videoEncoder->time_base);
        // The encoder needs rising timestamps, and rounding can repeat one.
        if (pts <= videoLastPts)
            pts = videoLastPts + 1;
        videoLastPts = pts;
        scaledFrame->pts = pts;
        const int sent = avcodec_send_frame(videoEncoder.get(), scaledFrame.get());
        if (sent < 0) {
            outcome.error = QStringLiteral("Could not encode the video: %1.")
                                .arg(avErrorText(sent));
            return false;
        }
        if (!writePackets(videoEncoder.get(), outVideo, output.get(), cancel, &outcome))
            return false;
        const double span = double(endUs - startUs);
        if (span > 0)
            reportProgress(double(timestampUs - startUs) / span * 100.0);
        return true;
    };

    auto drainAudio = [&](bool final) -> bool {
        if (!audioEncoder || !audioOutputFrame)
            return true;
        const int frameSize = std::max(1, audioEncoder->frame_size);
        while (!pendingAudio.empty()
               && pendingAudio[0].size() >= size_t(frameSize)) {
            if (cancel.cancelled()) {
                outcome.cancelled = true;
                return false;
            }
            if (av_frame_make_writable(audioOutputFrame.get()) < 0) {
                outcome.error = QStringLiteral("Could not allocate audio buffers.");
                return false;
            }
            for (int channel = 0; channel < audioChannels; ++channel) {
                auto *dst = reinterpret_cast<float *>(audioOutputFrame->data[channel]);
                auto &queue = pendingAudio[size_t(channel)];
                for (int i = 0; i < frameSize; ++i) {
                    dst[i] = queue.front();
                    queue.pop_front();
                }
            }
            audioOutputFrame->pts = audioEmittedSamples;
            audioEmittedSamples += frameSize;
            const int sent = avcodec_send_frame(audioEncoder.get(), audioOutputFrame.get());
            if (sent < 0) {
                outcome.error = QStringLiteral("Could not encode the audio: %1.")
                                    .arg(avErrorText(sent));
                return false;
            }
            if (!writePackets(audioEncoder.get(), outAudio, output.get(), cancel, &outcome))
                return false;
        }
        // The last frame is padded with silence.
        if (final && !pendingAudio.empty() && !pendingAudio[0].empty()) {
            if (av_frame_make_writable(audioOutputFrame.get()) < 0) {
                outcome.error = QStringLiteral("Could not allocate audio buffers.");
                return false;
            }
            for (int channel = 0; channel < audioChannels; ++channel) {
                auto *dst = reinterpret_cast<float *>(audioOutputFrame->data[channel]);
                auto &queue = pendingAudio[size_t(channel)];
                int i = 0;
                for (; i < frameSize && !queue.empty(); ++i) {
                    dst[i] = queue.front();
                    queue.pop_front();
                }
                for (; i < frameSize; ++i)
                    dst[i] = 0.0f;
            }
            audioOutputFrame->pts = audioEmittedSamples;
            audioEmittedSamples += frameSize;
            const int sent = avcodec_send_frame(audioEncoder.get(), audioOutputFrame.get());
            if (sent < 0) {
                outcome.error = QStringLiteral("Could not encode the audio: %1.")
                                    .arg(avErrorText(sent));
                return false;
            }
            if (!writePackets(audioEncoder.get(), outAudio, output.get(), cancel, &outcome))
                return false;
        }
        return true;
    };

    auto encodeAudioFrame = [&](AVFrame *frame, qint64 timestampUs) -> bool {
        if (!audioEncoder)
            return true;
        if (timestampUs >= endUs) {
            audioDone = true;
            return true;
        }
        const int inputChannels = frame->ch_layout.nb_channels > 0
            ? frame->ch_layout.nb_channels
            : (audioDecoder->ch_layout.nb_channels > 0
                   ? audioDecoder->ch_layout.nb_channels : 1);
        const int inputRate = frame->sample_rate > 0 ? frame->sample_rate
                                                      : audioDecoder->sample_rate;
        const int inputFormat = frame->format;
        if (inputChannels <= 0 || inputRate <= 0 || inputFormat < 0)
            return true;
        if (!resampler || swrInputFormat != inputFormat || swrInputRate != inputRate
            || swrInputChannels != inputChannels) {
            AVChannelLayout inputLayout;
            av_channel_layout_default(&inputLayout, inputChannels);
            if (frame->ch_layout.nb_channels > 0)
                av_channel_layout_copy(&inputLayout, &frame->ch_layout);
            SwrContext *rawSwr = nullptr;
            const int setup = swr_alloc_set_opts2(
                &rawSwr, &audioEncoder->ch_layout, audioEncoder->sample_fmt,
                audioEncoder->sample_rate, &inputLayout,
                static_cast<AVSampleFormat>(inputFormat), inputRate, 0, nullptr);
            av_channel_layout_uninit(&inputLayout);
            if (setup < 0 || !rawSwr || swr_init(rawSwr) < 0) {
                if (rawSwr)
                    swr_free(&rawSwr);
                outcome.error = QStringLiteral("Could not initialize the audio resampler.");
                return false;
            }
            resampler.reset(rawSwr);
            swrInputFormat = inputFormat;
            swrInputRate = inputRate;
            swrInputChannels = inputChannels;
        }
        const int maxOut = std::max(1, swr_get_out_samples(resampler.get(),
                                                           frame->nb_samples));
        uint8_t **convertedData = nullptr;
        int lineSize = 0;
        if (av_samples_alloc_array_and_samples(&convertedData, &lineSize,
                                               audioChannels, maxOut,
                                               audioEncoder->sample_fmt, 0) < 0) {
            outcome.error = QStringLiteral("Could not allocate audio buffers.");
            return false;
        }
        const int converted = swr_convert(resampler.get(), convertedData, maxOut,
                                          const_cast<const uint8_t **>(frame->extended_data),
                                          frame->nb_samples);
        if (converted < 0) {
            av_freep(&convertedData[0]);
            av_freep(&convertedData);
            outcome.error = QStringLiteral("Could not resample the audio.");
            return false;
        }
        const qint64 frameStartSample = av_rescale_q(timestampUs, AVRational{1, 1000000},
                                                      AVRational{1, audioEncoder->sample_rate});
        const qint64 frameEndSample = frameStartSample + converted;
        audioTimelineSample = std::max(audioTimelineSample, frameEndSample);
        // Keep only the samples inside the trimmed range.
        const qint64 begin = std::max(frameStartSample, audioStartSample);
        const qint64 end = std::min(frameEndSample, audioEndSample);
        if (end > begin) {
            const int from = int(begin - frameStartSample);
            const int count = int(end - begin);
            for (int channel = 0; channel < audioChannels; ++channel) {
                const auto *src = reinterpret_cast<const float *>(convertedData[channel]);
                auto &queue = pendingAudio[size_t(channel)];
                for (int i = 0; i < count; ++i)
                    queue.push_back(src[from + i]);
            }
        }
        av_freep(&convertedData[0]);
        av_freep(&convertedData);
        if (!drainAudio(false))
            return false;
        const double span = double(endUs - startUs);
        if (span > 0)
            reportProgress(double(std::min(timestampUs + qint64(frame->nb_samples) * 1000000
                                                / std::max(1, inputRate),
                                            endUs) - startUs)
                           / span * 100.0);
        return true;
    };

    auto receiveVideo = [&]() -> bool {
        while (true) {
            const int rc = avcodec_receive_frame(videoDecoder.get(), decodedFrame.get());
            if (rc == AVERROR(EAGAIN) || rc == AVERROR_EOF)
                return true;
            if (rc < 0) {
                outcome.error = QStringLiteral("Could not decode the video: %1.")
                                    .arg(avErrorText(rc));
                return false;
            }
            if (cancel.cancelled()) {
                outcome.cancelled = true;
                av_frame_unref(decodedFrame.get());
                return false;
            }
            const qint64 timestamp = frameTimeUs(decodedFrame.get(), inVideo, startUs);
            const bool keep = encodeVideoFrame(decodedFrame.get(), timestamp);
            av_frame_unref(decodedFrame.get());
            if (!keep)
                return false;
            if (videoDone)
                return true;
        }
    };

    auto receiveAudio = [&]() -> bool {
        if (!audioDecoder)
            return true;
        while (true) {
            const int rc = avcodec_receive_frame(audioDecoder.get(), decodedFrame.get());
            if (rc == AVERROR(EAGAIN) || rc == AVERROR_EOF)
                return true;
            if (rc < 0) {
                outcome.error = QStringLiteral("Could not decode the audio: %1.")
                                    .arg(avErrorText(rc));
                return false;
            }
            if (cancel.cancelled()) {
                outcome.cancelled = true;
                av_frame_unref(decodedFrame.get());
                return false;
            }
            const qint64 timestamp = frameTimeUs(decodedFrame.get(), inAudio, audioFallbackUs);
            const qint64 durationUs = int64_t(decodedFrame->nb_samples) * 1000000
                / std::max(1, decodedFrame->sample_rate > 0 ? decodedFrame->sample_rate
                                                             : audioDecoder->sample_rate);
            audioFallbackUs = timestamp + durationUs;
            const bool keep = encodeAudioFrame(decodedFrame.get(), timestamp);
            av_frame_unref(decodedFrame.get());
            if (!keep)
                return false;
            if (audioDone)
                return true;
        }
    };

    Packet packet(av_packet_alloc());
    if (!packet) {
        outcome.error = QStringLiteral("The encoder is out of memory.");
        return outcome;
    }

    while (!(videoDone && audioDone)) {
        if (cancel.cancelled()) {
            outcome.cancelled = true;
            return outcome;
        }
        const int read = av_read_frame(input.get(), packet.get());
        if (read == AVERROR_EOF)
            break;
        if (read < 0) {
            if (cancel.cancelled())
                outcome.cancelled = true;
            else
                outcome.error = QStringLiteral("Could not read the source video: %1.")
                                    .arg(avErrorText(read));
            return outcome;
        }
        if (packet->stream_index == videoIndex && !videoDone) {
            int sent = avcodec_send_packet(videoDecoder.get(), packet.get());
            if (sent == AVERROR(EAGAIN)) {
                if (!receiveVideo())
                    return outcome;
                sent = avcodec_send_packet(videoDecoder.get(), packet.get());
            }
            if (sent < 0 && sent != AVERROR_EOF) {
                outcome.error = QStringLiteral("Could not decode the video: %1.")
                                    .arg(avErrorText(sent));
                return outcome;
            }
            if (!receiveVideo())
                return outcome;
        } else if (audioDecoder && packet->stream_index == audioIndex && !audioDone) {
            int sent = avcodec_send_packet(audioDecoder.get(), packet.get());
            if (sent == AVERROR(EAGAIN)) {
                if (!receiveAudio())
                    return outcome;
                sent = avcodec_send_packet(audioDecoder.get(), packet.get());
            }
            if (sent < 0 && sent != AVERROR_EOF) {
                outcome.error = QStringLiteral("Could not decode the audio: %1.")
                                    .arg(avErrorText(sent));
                return outcome;
            }
            if (!receiveAudio())
                return outcome;
        }
        av_packet_unref(packet.get());
    }
    av_packet_unref(packet.get());

    // Decoders hold back frames. An empty packet makes them give up the rest.
    auto flushDecoder = [&](AVCodecContext *decoder, auto &&receive) -> bool {
        if (!decoder)
            return true;
        const int sent = avcodec_send_packet(decoder, nullptr);
        if (sent < 0 && sent != AVERROR_EOF) {
            outcome.error = QStringLiteral("Could not finish decoding the clip.");
            return false;
        }
        return receive();
    };
    if (!videoDone && !flushDecoder(videoDecoder.get(), receiveVideo))
        return outcome;
    if (!audioDone && !flushDecoder(audioDecoder.get(), receiveAudio))
        return outcome;

    // Flush resampler and pending audio frames.
    if (audioEncoder) {
        if (resampler) {
            while (true) {
                if (cancel.cancelled()) {
                    outcome.cancelled = true;
                    return outcome;
                }
                const int maxOut = 4096;
                uint8_t **convertedData = nullptr;
                int lineSize = 0;
                if (av_samples_alloc_array_and_samples(&convertedData, &lineSize,
                                                       audioChannels, maxOut,
                                                       audioEncoder->sample_fmt, 0) < 0) {
                    outcome.error = QStringLiteral("Could not allocate audio buffers.");
                    return outcome;
                }
                const int converted = swr_convert(resampler.get(), convertedData, maxOut,
                                                  nullptr, 0);
                if (converted <= 0) {
                    av_freep(&convertedData[0]);
                    av_freep(&convertedData);
                    break;
                }
                const qint64 begin = std::max(audioTimelineSample, audioStartSample);
                const qint64 end = std::min(audioTimelineSample + converted,
                                            audioEndSample);
                if (end > begin) {
                    const int from = int(begin - audioTimelineSample);
                    const int count = int(end - begin);
                    for (int channel = 0; channel < audioChannels; ++channel) {
                        const auto *src = reinterpret_cast<const float *>(convertedData[channel]);
                        auto &queue = pendingAudio[size_t(channel)];
                        for (int i = 0; i < count; ++i)
                            queue.push_back(src[from + i]);
                    }
                }
                audioTimelineSample += converted;
                av_freep(&convertedData[0]);
                av_freep(&convertedData);
            }
        }
        if (!drainAudio(true))
            return outcome;
        const int sent = avcodec_send_frame(audioEncoder.get(), nullptr);
        if (sent < 0 && sent != AVERROR_EOF) {
            outcome.error = QStringLiteral("Could not finish encoding the audio.");
            return outcome;
        }
        if (!writePackets(audioEncoder.get(), outAudio, output.get(), cancel, &outcome))
            return outcome;
    }

    {
        const int sent = avcodec_send_frame(videoEncoder.get(), nullptr);
        if (sent < 0 && sent != AVERROR_EOF) {
            outcome.error = QStringLiteral("Could not finish encoding the video.");
            return outcome;
        }
        if (!writePackets(videoEncoder.get(), outVideo, output.get(), cancel, &outcome))
            return outcome;
    }

    if (!outcome.error.isEmpty() || outcome.cancelled)
        return outcome;
    const int trailer = av_write_trailer(output.get());
    if (trailer < 0) {
        outcome.error = QStringLiteral("Could not finish writing the clip: %1.")
                            .arg(avErrorText(trailer));
        return outcome;
    }
    reportProgress(100.0);
    outcome.ok = true;
    return outcome;
}

} // namespace vb::mp

EncodeLane::EncodeLane(Progress progress, QObject *parent)
    : Lane(parent)
    , _progress(std::move(progress))
{
}

vb::ipc::Reply EncodeLane::execute(const JobPtr &job)
{
    const QJsonObject &request = job->request;
    vb::mp::EncodeRequest trim;
    trim.sourcePath = request.value(QStringLiteral("srcPath")).toString();
    trim.outputPath = request.value(QStringLiteral("tempPath")).toString();
    trim.startMs = request.value(QStringLiteral("startMs")).toVariant().toLongLong();
    trim.endMs = request.value(QStringLiteral("endMs")).toVariant().toLongLong();
    const auto report = [this, job](double percent) {
        if (_progress)
            _progress(job, percent);
    };
    const vb::mp::EncodeOutcome outcome = vb::mp::encodeRange(trim, job->cancel, report);
    if (outcome.cancelled || job->cancelled())
        return vb::ipc::Reply::fail(QStringLiteral("cancelled"),
                                     QStringLiteral("The encode was cancelled."));
    if (!outcome.ok)
        return vb::ipc::Reply::fail(
            QStringLiteral("failed"),
            outcome.error.isEmpty() ? QStringLiteral("Could not encode the clip.")
                                    : outcome.error);
    return vb::ipc::Reply::ok();
}
