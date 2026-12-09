/* Generate an original synthetic two-frame fixture with genuine HEVC Dolby Vision RPU payloads.
 * This file requires the FFmpeg 7.1 libavcodec, libavformat and libavutil headers and libraries.
 * Usage: generate PROFILE(5|8) OUTPUT.mkv [two length-prefixed HDR10+ SEI NAL units]
 */
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/dovi_meta.h>
#include <libavutil/opt.h>

static void check(int code, const char *op) {
    if (code < 0) {
        fprintf(stderr,"%s: %s\n",op,av_err2str(code)); exit(1);
    }
}

static void add_rpu(AVFrame *frame, int profile, int number) {
    size_t size;
    AVDOVIMetadata *meta = av_dovi_metadata_alloc(&size);
    if (!meta) exit(1);
    AVDOVIRpuDataHeader *h = av_dovi_get_header(meta);
    h->rpu_type = 2;
    h->rpu_format = 18;
    h->vdr_rpu_profile = profile == 5 ? 0 : 1;
    h->vdr_rpu_normalized_idc = 1;
    h->coef_log2_denom = 23;
    h->bl_video_full_range_flag = profile == 5;
    h->bl_bit_depth = h->el_bit_depth = 10;
    h->vdr_bit_depth = 12;
    h->disable_residual_flag = 1;
    AVDOVIDataMapping *m = av_dovi_get_mapping(meta);
    m->nlq_method_idc = AV_DOVI_NLQ_NONE;
    m->num_x_partitions = m->num_y_partitions = 1;
    for (int i=0;i<3;i++) {
        AVDOVIReshapingCurve *c = &m->curves[i];
        c->num_pivots=2; c->pivots[0]=0; c->pivots[1]=1023;
        c->mapping_idc[0]=AV_DOVI_MAPPING_POLYNOMIAL; c->poly_order[0]=1;
        c->poly_coef[0][1] = 1LL << h->coef_log2_denom;
    }
    AVDOVIColorMetadata *color = av_dovi_get_color(meta);
    for (int i=0;i<9;i++) {
        int unit = (i % 4) == 0;
        color->ycc_to_rgb_matrix[i]=(AVRational){unit,1};
        color->rgb_to_lms_matrix[i]=(AVRational){unit,1};
    }
    for (int i=0;i<3;i++) color->ycc_to_rgb_offset[i]=(AVRational){0,1};
    color->scene_refresh_flag = 1;
    color->signal_eotf = 65535;
    color->signal_bit_depth = 12;
    color->signal_full_range_flag = 1;
    color->source_max_pq = 3079;
    color->source_diagonal = 55;
    meta->num_ext_blocks=1;
    AVDOVIDmData *dm = av_dovi_get_ext(meta,0);
    dm->level=1; dm->l1.min_pq=6; dm->l1.max_pq=3000+20*number; dm->l1.avg_pq=1300+10*number;
    AVFrameSideData *sd = av_frame_new_side_data(frame, AV_FRAME_DATA_DOVI_METADATA, size);
    if (!sd) exit(1);
    memcpy(sd->data,meta,size);
    av_free(meta);
}

/* An optional file supplies one additional registered T.35 prefix NAL per frame.
 * The first byte of each record is its EBSP length (the fixture needs < 255).
 */
static void add_sei(AVPacket *pkt, FILE *sei) {
    if (!sei) return;
    int size = fgetc(sei);
    if (size < 1 || pkt->size < 4) exit(1);
    uint8_t nal[256];
    if (fread(nal,1,size,sei) != (size_t)size) exit(1);
    const int annex_b = !memcmp(pkt->data,"\x00\x00\x00\x01",4) || !memcmp(pkt->data,"\x00\x00\x01",3);
    const int oldsize = pkt->size;
    check(av_grow_packet(pkt,size+4),"prepend HDR10+ SEI");
    memmove(pkt->data+size+4,pkt->data,oldsize);
    memset(pkt->data,0,3); pkt->data[3] = annex_b ? 1 : size;
    memcpy(pkt->data+4,nal,size);
}

static void drain(AVCodecContext *c, AVFormatContext *out, AVStream *stream, FILE *sei) {
    AVPacket *pkt=av_packet_alloc();
    for (;;) {
        int ret = avcodec_receive_packet(c,pkt);
        if (ret == AVERROR(EAGAIN) || ret == AVERROR_EOF) break;
        check(ret,"receive");
        add_sei(pkt,sei);
        pkt->stream_index=stream->index;
        if (!pkt->duration) pkt->duration=1;
        av_packet_rescale_ts(pkt,c->time_base,stream->time_base);
        check(av_interleaved_write_frame(out,pkt),"write packet");
    }
    av_packet_free(&pkt);
}

int main(int argc, char **argv) {
    if ((argc!=3 && argc!=4) || (strcmp(argv[1],"5") && strcmp(argv[1],"8"))) return 2;
    const int p=atoi(argv[1]);
    FILE *sei = argc==4 ? fopen(argv[3],"rb") : NULL;
    if (argc==4 && !sei) return 1;
    av_log_set_level(AV_LOG_ERROR);
    const AVCodec *encoder=avcodec_find_encoder_by_name("libx265");
    if (!encoder) return 1;
    AVCodecContext *c=avcodec_alloc_context3(encoder);
    c->width=160; c->height=96; c->time_base=(AVRational){1,2}; c->framerate=(AVRational){2,1}; c->pix_fmt=AV_PIX_FMT_YUV420P10LE;
    c->color_primaries=p==8?AVCOL_PRI_BT2020:AVCOL_PRI_UNSPECIFIED;
    c->color_trc=p==8?AVCOL_TRC_SMPTE2084:AVCOL_TRC_UNSPECIFIED;
    c->colorspace=p==8?AVCOL_SPC_BT2020_NCL:AVCOL_SPC_UNSPECIFIED;
    c->color_range=p==8?AVCOL_RANGE_MPEG:AVCOL_RANGE_JPEG;
    c->flags|=AV_CODEC_FLAG_GLOBAL_HEADER; c->bit_rate=500000;
    AVDictionary *opts=NULL;
    av_dict_set(&opts,"dolbyvision","1",0);
    av_dict_set(&opts,"preset","ultrafast",0);
    const char *params = p==8 ? "log-level=error:pools=1:frame-threads=1:vbv-maxrate=1500:vbv-bufsize=1500:keyint=1:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,300" : "log-level=error:pools=1:frame-threads=1:vbv-maxrate=1500:vbv-bufsize=1500:keyint=1";
    av_dict_set(&opts,"x265-params",params,0);
    check(avcodec_open2(c,encoder,&opts),"open encoder");
    av_dict_free(&opts);
    AVFormatContext *out=NULL;
    check(avformat_alloc_output_context2(&out,NULL,NULL,argv[2]),"output");
    out->strict_std_compliance=FF_COMPLIANCE_UNOFFICIAL;
    AVStream *stream=avformat_new_stream(out,NULL);
    stream->time_base=c->time_base;
    stream->avg_frame_rate=c->framerate;
    check(avcodec_parameters_from_context(stream->codecpar,c),"codec parameters");
    check(avio_open(&out->pb,argv[2],AVIO_FLAG_WRITE),"open output file");
    check(avformat_write_header(out,NULL),"write header");
    for (int i=0;i<2;i++) {
        AVFrame *f=av_frame_alloc(); f->format=c->pix_fmt; f->width=c->width; f->height=c->height; f->pts=i;
        f->color_range=c->color_range; f->color_primaries=c->color_primaries; f->color_trc=c->color_trc; f->colorspace=c->colorspace;
        check(av_frame_get_buffer(f,32),"frame buffer");
        for (int ch=0;ch<3;ch++) for(int y=0;y<(ch?c->height/2:c->height);y++) {
            uint16_t *line=(uint16_t *)(f->data[ch]+y*f->linesize[ch]);
            for(int x=0;x<(ch?c->width/2:c->width);x++) line[x]=ch?512:64+3*x+8*i;
        }
        add_rpu(f,p,i);
        check(avcodec_send_frame(c,f),"send frame"); av_frame_free(&f); drain(c,out,stream,sei);
    }
    check(avcodec_send_frame(c,NULL),"flush encoder"); drain(c,out,stream,sei);
    check(av_write_trailer(out),"write trailer");
    if (sei) fclose(sei);
    avio_closep(&out->pb); avformat_free_context(out); avcodec_free_context(&c);
    return 0;
}
