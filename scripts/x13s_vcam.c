// SPDX-License-Identifier: GPL-2.0-only
/*
 * ThinkPad X13s Virtual V4L2 MJPEG Camera Driver (x13s_vcam)
 *
 * Bridges the userspace Soft-ISP daemon (x13s_cam_isp, which captures RAW10
 * Bayer frames from qcom-camss + ov5675 and encodes processed MJPEG) to
 * Android's standard V4L2 External Camera Provider HAL.
 *
 * Interfaces:
 *   - /dev/videoN       : Standard single-plane V4L2_CAP_VIDEO_CAPTURE MJPEG
 *                         node (1280x720@30fps, 640x480@30fps) via vb2-vmalloc.
 *   - /dev/x13s_vcam_feed: Misc char device for x13s_cam_isp:
 *                          * poll() wakes on STREAMON/STREAMOFF state changes
 *                            so the sensor stays powered off when idle.
 *                          * ioctl(X13S_VCAM_IOC_GET_STATE) returns active
 *                            streaming flag and requested width/height.
 *                          * write() injects a completed MJPEG frame into the
 *                            next queued vb2 capture buffer.
 */

#include <linux/ioctl.h>
#include <linux/list.h>
#include <linux/miscdevice.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/poll.h>
#include <linux/slab.h>
#include <linux/spinlock.h>
#include <linux/uaccess.h>
#include <linux/videodev2.h>
#include <linux/wait.h>
#include <media/v4l2-device.h>
#include <media/v4l2-ioctl.h>
#include <media/videobuf2-v4l2.h>
#include <media/videobuf2-vmalloc.h>

#define X13S_VCAM_NAME		"x13s-vcam"
#define X13S_VCAM_FEED_NAME	"x13s_vcam_feed"
#define X13S_VCAM_MAX_WIDTH	1280
#define X13S_VCAM_MAX_HEIGHT	720
#define X13S_VCAM_DEFAULT_FPS	30

struct x13s_vcam_state {
	__u32 streaming;
	__u32 width;
	__u32 height;
	__u32 state_seq;
};

#define X13S_VCAM_IOC_MAGIC	'X'
#define X13S_VCAM_IOC_GET_STATE	_IOR(X13S_VCAM_IOC_MAGIC, 1, struct x13s_vcam_state)

struct x13s_vcam_mode {
	u32 width;
	u32 height;
};

static const struct x13s_vcam_mode x13s_vcam_modes[] = {
	{ 1280, 720 },
	{ 640,  480 },
};

struct x13s_vcam_buf {
	struct vb2_v4l2_buffer vb;
	struct list_head list;
};

struct x13s_vcam_dev {
	struct v4l2_device v4l2_dev;
	struct video_device vdev;
	struct vb2_queue queue;
	struct miscdevice feed_misc;

	struct mutex lock;
	spinlock_t slock;
	struct list_head buf_list;
	wait_queue_head_t state_wq;

	struct v4l2_pix_format pix;
	u32 streaming;
	u32 state_seq;
	u32 frame_seq;
};

struct x13s_vcam_feed_ctx {
	u32 last_seq;
};

static struct x13s_vcam_dev *g_vcam;

static const struct x13s_vcam_mode *x13s_vcam_pick_mode(u32 w, u32 h)
{
	if (w <= 640 && h <= 480)
		return &x13s_vcam_modes[1];
	return &x13s_vcam_modes[0];
}

static void x13s_vcam_fill_pix(struct v4l2_pix_format *pix, u32 w, u32 h)
{
	const struct x13s_vcam_mode *m = x13s_vcam_pick_mode(w, h);

	memset(pix, 0, sizeof(*pix));
	pix->width = m->width;
	pix->height = m->height;
	pix->pixelformat = V4L2_PIX_FMT_MJPEG;
	pix->field = V4L2_FIELD_NONE;
	pix->bytesperline = 0;
	/* Generous upper bound for baseline MJPEG frame payload */
	pix->sizeimage = m->width * m->height;
	pix->colorspace = V4L2_COLORSPACE_SRGB;
	pix->xfer_func = V4L2_XFER_FUNC_SRGB;
	pix->ycbcr_enc = V4L2_YCBCR_ENC_601;
	pix->quantization = V4L2_QUANTIZATION_FULL_RANGE;
}

/* -------------------------------------------------------------------------
 * videobuf2 queue callbacks
 * ------------------------------------------------------------------------- */
static int x13s_vcam_queue_setup(struct vb2_queue *vq,
				 unsigned int *nbuffers,
				 unsigned int *nplanes,
				 unsigned int sizes[],
				 struct device *alloc_devs[])
{
	struct x13s_vcam_dev *dev = vb2_get_drv_priv(vq);
	unsigned int size = dev->pix.sizeimage;

	if (*nbuffers < 2)
		*nbuffers = 2;
	if (*nbuffers > 8)
		*nbuffers = 8;

	if (*nplanes)
		return sizes[0] < size ? -EINVAL : 0;

	*nplanes = 1;
	sizes[0] = size;
	return 0;
}

static int x13s_vcam_buf_prepare(struct vb2_buffer *vb)
{
	struct x13s_vcam_dev *dev = vb2_get_drv_priv(vb->vb2_queue);

	if (vb2_plane_size(vb, 0) < dev->pix.sizeimage)
		return -EINVAL;
	return 0;
}

static void x13s_vcam_buf_queue(struct vb2_buffer *vb)
{
	struct x13s_vcam_dev *dev = vb2_get_drv_priv(vb->vb2_queue);
	struct vb2_v4l2_buffer *vbuf = to_vb2_v4l2_buffer(vb);
	struct x13s_vcam_buf *buf = container_of(vbuf, struct x13s_vcam_buf, vb);
	unsigned long flags;

	spin_lock_irqsave(&dev->slock, flags);
	list_add_tail(&buf->list, &dev->buf_list);
	spin_unlock_irqrestore(&dev->slock, flags);
}

static int x13s_vcam_start_streaming(struct vb2_queue *vq, unsigned int count)
{
	struct x13s_vcam_dev *dev = vb2_get_drv_priv(vq);
	unsigned long flags;

	spin_lock_irqsave(&dev->slock, flags);
	dev->streaming = 1;
	dev->frame_seq = 0;
	dev->state_seq++;
	spin_unlock_irqrestore(&dev->slock, flags);

	wake_up_interruptible_all(&dev->state_wq);
	pr_info("x13s_vcam: stream ON (%ux%u MJPEG)\n",
		dev->pix.width, dev->pix.height);
	return 0;
}

static void x13s_vcam_stop_streaming(struct vb2_queue *vq)
{
	struct x13s_vcam_dev *dev = vb2_get_drv_priv(vq);
	struct x13s_vcam_buf *buf, *tmp;
	unsigned long flags;

	spin_lock_irqsave(&dev->slock, flags);
	dev->streaming = 0;
	dev->state_seq++;
	list_for_each_entry_safe(buf, tmp, &dev->buf_list, list) {
		list_del(&buf->list);
		vb2_buffer_done(&buf->vb.vb2_buf, VB2_BUF_STATE_ERROR);
	}
	spin_unlock_irqrestore(&dev->slock, flags);

	wake_up_interruptible_all(&dev->state_wq);
	pr_info("x13s_vcam: stream OFF\n");
}

static const struct vb2_ops x13s_vcam_vb2_ops = {
	.queue_setup     = x13s_vcam_queue_setup,
	.buf_prepare     = x13s_vcam_buf_prepare,
	.buf_queue       = x13s_vcam_buf_queue,
	.start_streaming = x13s_vcam_start_streaming,
	.stop_streaming  = x13s_vcam_stop_streaming,
	.wait_prepare    = vb2_ops_wait_prepare,
	.wait_finish     = vb2_ops_wait_finish,
};

/* -------------------------------------------------------------------------
 * V4L2 ioctl callbacks
 * ------------------------------------------------------------------------- */
static int x13s_vcam_querycap(struct file *file, void *fh,
			      struct v4l2_capability *cap)
{
	strscpy(cap->driver, X13S_VCAM_NAME, sizeof(cap->driver));
	strscpy(cap->card, "ThinkPad X13s Camera", sizeof(cap->card));
	strscpy(cap->bus_info, "platform:x13s-vcam", sizeof(cap->bus_info));
	return 0;
}

static int x13s_vcam_enum_fmt(struct file *file, void *fh,
			      struct v4l2_fmtdesc *f)
{
	if (f->index > 0)
		return -EINVAL;

	f->pixelformat = V4L2_PIX_FMT_MJPEG;
	f->flags = V4L2_FMT_FLAG_COMPRESSED;
	strscpy(f->description, "Motion-JPEG", sizeof(f->description));
	return 0;
}

static int x13s_vcam_g_fmt(struct file *file, void *fh, struct v4l2_format *f)
{
	struct x13s_vcam_dev *dev = video_drvdata(file);

	f->fmt.pix = dev->pix;
	return 0;
}

static int x13s_vcam_try_fmt(struct file *file, void *fh, struct v4l2_format *f)
{
	x13s_vcam_fill_pix(&f->fmt.pix, f->fmt.pix.width, f->fmt.pix.height);
	return 0;
}

static int x13s_vcam_s_fmt(struct file *file, void *fh, struct v4l2_format *f)
{
	struct x13s_vcam_dev *dev = video_drvdata(file);

	if (vb2_is_busy(&dev->queue))
		return -EBUSY;

	x13s_vcam_fill_pix(&dev->pix, f->fmt.pix.width, f->fmt.pix.height);
	f->fmt.pix = dev->pix;
	return 0;
}

static int x13s_vcam_enum_framesizes(struct file *file, void *fh,
				     struct v4l2_frmsizeenum *fsize)
{
	if (fsize->pixel_format != V4L2_PIX_FMT_MJPEG)
		return -EINVAL;
	if (fsize->index >= ARRAY_SIZE(x13s_vcam_modes))
		return -EINVAL;

	fsize->type = V4L2_FRMSIZE_TYPE_DISCRETE;
	fsize->discrete.width = x13s_vcam_modes[fsize->index].width;
	fsize->discrete.height = x13s_vcam_modes[fsize->index].height;
	return 0;
}

static const u32 x13s_vcam_fps[] = { 30, 15 };

static int x13s_vcam_enum_frameintervals(struct file *file, void *fh,
					 struct v4l2_frmivalenum *fival)
{
	size_t i;
	bool valid = false;

	if (fival->pixel_format != V4L2_PIX_FMT_MJPEG ||
	    fival->index >= ARRAY_SIZE(x13s_vcam_fps))
		return -EINVAL;

	for (i = 0; i < ARRAY_SIZE(x13s_vcam_modes); i++) {
		if (x13s_vcam_modes[i].width == fival->width &&
		    x13s_vcam_modes[i].height == fival->height) {
			valid = true;
			break;
		}
	}
	if (!valid)
		return -EINVAL;

	fival->type = V4L2_FRMIVAL_TYPE_DISCRETE;
	fival->discrete.numerator = 1;
	fival->discrete.denominator = x13s_vcam_fps[fival->index];
	return 0;
}

static int x13s_vcam_g_parm(struct file *file, void *fh,
			    struct v4l2_streamparm *parm)
{
	if (parm->type != V4L2_BUF_TYPE_VIDEO_CAPTURE)
		return -EINVAL;

	parm->parm.capture.capability = V4L2_CAP_TIMEPERFRAME;
	parm->parm.capture.timeperframe.numerator = 1;
	parm->parm.capture.timeperframe.denominator = X13S_VCAM_DEFAULT_FPS;
	parm->parm.capture.readbuffers = 2;
	return 0;
}

static int x13s_vcam_s_parm(struct file *file, void *fh,
			    struct v4l2_streamparm *parm)
{
	return x13s_vcam_g_parm(file, fh, parm);
}

static int x13s_vcam_enum_input(struct file *file, void *fh,
				struct v4l2_input *inp)
{
	if (inp->index > 0)
		return -EINVAL;

	inp->type = V4L2_INPUT_TYPE_CAMERA;
	strscpy(inp->name, "OV5675 Front Camera", sizeof(inp->name));
	return 0;
}

static int x13s_vcam_g_input(struct file *file, void *fh, unsigned int *i)
{
	*i = 0;
	return 0;
}

static int x13s_vcam_s_input(struct file *file, void *fh, unsigned int i)
{
	return i == 0 ? 0 : -EINVAL;
}

static const struct v4l2_ioctl_ops x13s_vcam_ioctl_ops = {
	.vidioc_querycap            = x13s_vcam_querycap,
	.vidioc_enum_fmt_vid_cap    = x13s_vcam_enum_fmt,
	.vidioc_g_fmt_vid_cap       = x13s_vcam_g_fmt,
	.vidioc_try_fmt_vid_cap     = x13s_vcam_try_fmt,
	.vidioc_s_fmt_vid_cap       = x13s_vcam_s_fmt,
	.vidioc_enum_framesizes     = x13s_vcam_enum_framesizes,
	.vidioc_enum_frameintervals = x13s_vcam_enum_frameintervals,
	.vidioc_g_parm              = x13s_vcam_g_parm,
	.vidioc_s_parm              = x13s_vcam_s_parm,
	.vidioc_enum_input          = x13s_vcam_enum_input,
	.vidioc_g_input             = x13s_vcam_g_input,
	.vidioc_s_input             = x13s_vcam_s_input,
	.vidioc_reqbufs             = vb2_ioctl_reqbufs,
	.vidioc_querybuf            = vb2_ioctl_querybuf,
	.vidioc_qbuf                = vb2_ioctl_qbuf,
	.vidioc_dqbuf               = vb2_ioctl_dqbuf,
	.vidioc_expbuf              = vb2_ioctl_expbuf,
	.vidioc_streamon            = vb2_ioctl_streamon,
	.vidioc_streamoff           = vb2_ioctl_streamoff,
};

static const struct v4l2_file_operations x13s_vcam_fops = {
	.owner          = THIS_MODULE,
	.open           = v4l2_fh_open,
	.release        = vb2_fop_release,
	.read           = vb2_fop_read,
	.poll           = vb2_fop_poll,
	.mmap           = vb2_fop_mmap,
	.unlocked_ioctl = video_ioctl2,
};

/* -------------------------------------------------------------------------
 * /dev/x13s_vcam_feed misc device (userspace Soft-ISP daemon side)
 * ------------------------------------------------------------------------- */
static int x13s_feed_open(struct inode *inode, struct file *file)
{
	struct x13s_vcam_feed_ctx *ctx;

	ctx = kzalloc(sizeof(*ctx), GFP_KERNEL);
	if (!ctx)
		return -ENOMEM;

	ctx->last_seq = 0;
	file->private_data = ctx;
	return 0;
}

static int x13s_feed_release(struct inode *inode, struct file *file)
{
	kfree(file->private_data);
	return 0;
}

static __poll_t x13s_feed_poll(struct file *file, poll_table *wait)
{
	struct x13s_vcam_feed_ctx *ctx = file->private_data;
	struct x13s_vcam_dev *dev = g_vcam;
	unsigned long flags;
	__poll_t mask = 0;

	poll_wait(file, &dev->state_wq, wait);

	spin_lock_irqsave(&dev->slock, flags);
	if (dev->streaming || dev->state_seq != ctx->last_seq)
		mask |= EPOLLIN | EPOLLRDNORM;
	spin_unlock_irqrestore(&dev->slock, flags);

	return mask;
}

static long x13s_feed_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
{
	struct x13s_vcam_feed_ctx *ctx = file->private_data;
	struct x13s_vcam_dev *dev = g_vcam;
	struct x13s_vcam_state st;
	unsigned long flags;

	if (cmd != X13S_VCAM_IOC_GET_STATE)
		return -ENOTTY;

	spin_lock_irqsave(&dev->slock, flags);
	st.streaming = dev->streaming;
	st.width = dev->pix.width;
	st.height = dev->pix.height;
	st.state_seq = dev->state_seq;
	ctx->last_seq = dev->state_seq;
	spin_unlock_irqrestore(&dev->slock, flags);

	if (copy_to_user((void __user *)arg, &st, sizeof(st)))
		return -EFAULT;

	return 0;
}

static ssize_t x13s_feed_write(struct file *file, const char __user *ubuf,
			       size_t count, loff_t *ppos)
{
	struct x13s_vcam_dev *dev = g_vcam;
	struct x13s_vcam_buf *buf = NULL;
	unsigned long flags;
	void *vaddr;
	unsigned long max_sz;

	if (count < 4 || count > (X13S_VCAM_MAX_WIDTH * X13S_VCAM_MAX_HEIGHT))
		return -EINVAL;

	spin_lock_irqsave(&dev->slock, flags);
	if (dev->streaming && !list_empty(&dev->buf_list)) {
		buf = list_first_entry(&dev->buf_list, struct x13s_vcam_buf, list);
		list_del(&buf->list);
	}
	spin_unlock_irqrestore(&dev->slock, flags);

	if (!buf)
		return count;

	max_sz = vb2_plane_size(&buf->vb.vb2_buf, 0);
	vaddr = vb2_plane_vaddr(&buf->vb.vb2_buf, 0);
	if (!vaddr || count > max_sz) {
		vb2_buffer_done(&buf->vb.vb2_buf, VB2_BUF_STATE_ERROR);
		return -EINVAL;
	}

	if (copy_from_user(vaddr, ubuf, count)) {
		vb2_buffer_done(&buf->vb.vb2_buf, VB2_BUF_STATE_ERROR);
		return -EFAULT;
	}

	vb2_set_plane_payload(&buf->vb.vb2_buf, 0, count);
	buf->vb.vb2_buf.timestamp = ktime_get_ns();
	buf->vb.sequence = dev->frame_seq++;
	buf->vb.field = V4L2_FIELD_NONE;
	vb2_buffer_done(&buf->vb.vb2_buf, VB2_BUF_STATE_DONE);

	return count;
}

static const struct file_operations x13s_feed_fops = {
	.owner          = THIS_MODULE,
	.open           = x13s_feed_open,
	.release        = x13s_feed_release,
	.poll           = x13s_feed_poll,
	.unlocked_ioctl = x13s_feed_ioctl,
	.write          = x13s_feed_write,
};

static int __init x13s_vcam_init(void)
{
	struct x13s_vcam_dev *dev;
	struct vb2_queue *q;
	int ret;

	dev = kzalloc(sizeof(*dev), GFP_KERNEL);
	if (!dev)
		return -ENOMEM;

	mutex_init(&dev->lock);
	spin_lock_init(&dev->slock);
	INIT_LIST_HEAD(&dev->buf_list);
	init_waitqueue_head(&dev->state_wq);
	x13s_vcam_fill_pix(&dev->pix, X13S_VCAM_MAX_WIDTH, X13S_VCAM_MAX_HEIGHT);

	strscpy(dev->v4l2_dev.name, X13S_VCAM_NAME, sizeof(dev->v4l2_dev.name));
	ret = v4l2_device_register(NULL, &dev->v4l2_dev);
	if (ret) {
		kfree(dev);
		return ret;
	}

	q = &dev->queue;
	q->type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
	q->io_modes = VB2_MMAP | VB2_READ;
	q->drv_priv = dev;
	q->buf_struct_size = sizeof(struct x13s_vcam_buf);
	q->ops = &x13s_vcam_vb2_ops;
	q->mem_ops = &vb2_vmalloc_memops;
	q->timestamp_flags = V4L2_BUF_FLAG_TIMESTAMP_MONOTONIC;
	q->min_queued_buffers = 1;
	q->lock = &dev->lock;

	ret = vb2_queue_init(q);
	if (ret)
		goto err_v4l2;

	strscpy(dev->vdev.name, X13S_VCAM_NAME, sizeof(dev->vdev.name));
	dev->vdev.v4l2_dev = &dev->v4l2_dev;
	dev->vdev.fops = &x13s_vcam_fops;
	dev->vdev.ioctl_ops = &x13s_vcam_ioctl_ops;
	dev->vdev.release = video_device_release_empty;
	dev->vdev.queue = q;
	dev->vdev.lock = &dev->lock;
	dev->vdev.device_caps = V4L2_CAP_VIDEO_CAPTURE | V4L2_CAP_STREAMING |
				V4L2_CAP_READWRITE;
	video_set_drvdata(&dev->vdev, dev);

	ret = video_register_device(&dev->vdev, VFL_TYPE_VIDEO, -1);
	if (ret)
		goto err_v4l2;

	dev->feed_misc.minor = MISC_DYNAMIC_MINOR;
	dev->feed_misc.name = X13S_VCAM_FEED_NAME;
	dev->feed_misc.fops = &x13s_feed_fops;
	dev->feed_misc.mode = 0666;
	g_vcam = dev;

	ret = misc_register(&dev->feed_misc);
	if (ret)
		goto err_vdev;

	pr_info("x13s_vcam: registered /dev/%s and /dev/%s\n",
		video_device_node_name(&dev->vdev), X13S_VCAM_FEED_NAME);
	return 0;

err_vdev:
	video_unregister_device(&dev->vdev);
err_v4l2:
	v4l2_device_unregister(&dev->v4l2_dev);
	kfree(dev);
	g_vcam = NULL;
	return ret;
}

static void __exit x13s_vcam_exit(void)
{
	if (!g_vcam)
		return;

	misc_deregister(&g_vcam->feed_misc);
	video_unregister_device(&g_vcam->vdev);
	v4l2_device_unregister(&g_vcam->v4l2_dev);
	kfree(g_vcam);
	g_vcam = NULL;
}

module_init(x13s_vcam_init);
module_exit(x13s_vcam_exit);

MODULE_AUTHOR("Googlebook OS ThinkPad X13s Port");
MODULE_DESCRIPTION("Virtual V4L2 MJPEG Camera Bridge for ThinkPad X13s Soft-ISP");
MODULE_LICENSE("GPL");
