use std::thread;
use std::time::Instant;

const MATH_SPV: &[u8] = include_bytes!("../math.spv");

fn measure_startup() -> u64 {
    let t0 = Instant::now();
    let instance = wgpu::Instance::new(wgpu::InstanceDescriptor::new_without_display_handle());
    let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
        power_preference: wgpu::PowerPreference::HighPerformance,
        ..Default::default()
    }))
    .unwrap();
    let (_device, _queue) = pollster::block_on(adapter.request_device(&Default::default())).unwrap();
    t0.elapsed().as_nanos() as u64
}

fn main() {
    let startup_ns = measure_startup();

    let instance = wgpu::Instance::new(wgpu::InstanceDescriptor::new_without_display_handle());
    let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
        power_preference: wgpu::PowerPreference::HighPerformance,
        ..Default::default()
    }))
    .unwrap();
    let adapter_name = adapter.get_info().name;
    let (device, queue) = pollster::block_on(adapter.request_device(&Default::default())).unwrap();

    // 2. Shader & pipeline creation.
    let mut pipeline_ns = [0u64; 10];
    for r in 0..11 {
        let t0 = Instant::now();
        let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: None,
            source: wgpu::util::make_spirv(MATH_SPV),
        });
        let _pip = device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
            label: None,
            layout: None,
            module: &module,
            entry_point: Some("main"),
            compilation_options: Default::default(),
            cache: None,
        });
        let dt = t0.elapsed().as_nanos() as u64;
        if r > 0 {
            pipeline_ns[r - 1] = dt;
        }
    }

    let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: None,
        source: wgpu::util::make_spirv(MATH_SPV),
    });
    let pipeline = device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
        label: None,
        layout: None,
        module: &module,
        entry_point: Some("main"),
        compilation_options: Default::default(),
        cache: None,
    });

    let small_buf = device.create_buffer(&wgpu::BufferDescriptor {
        label: None,
        size: 4096,
        usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC,
        mapped_at_creation: false,
    });
    let small_read = device.create_buffer(&wgpu::BufferDescriptor {
        label: None,
        size: 4096,
        usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let small_bg = device.create_bind_group(&wgpu::BindGroupDescriptor {
        label: None,
        layout: &pipeline.get_bind_group_layout(1),
        entries: &[wgpu::BindGroupEntry {
            binding: 0,
            resource: small_buf.as_entire_binding(),
        }],
    });

    let large_size = 65536 * 4;
    let large_buf = device.create_buffer(&wgpu::BufferDescriptor {
        label: None,
        size: large_size,
        usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC,
        mapped_at_creation: false,
    });
    let large_read = device.create_buffer(&wgpu::BufferDescriptor {
        label: None,
        size: large_size,
        usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let large_bg = device.create_bind_group(&wgpu::BindGroupDescriptor {
        label: None,
        layout: &pipeline.get_bind_group_layout(1),
        entries: &[wgpu::BindGroupEntry {
            binding: 0,
            resource: large_buf.as_entire_binding(),
        }],
    });

    // 3. CPU recording (1,000 dispatches).
    let mut cpu_record_ns = [0u64; 10];
    for r in 0..11 {
        let t0 = Instant::now();
        let mut enc = device.create_command_encoder(&Default::default());
        {
            let mut cp = enc.begin_compute_pass(&Default::default());
            cp.set_pipeline(&pipeline);
            cp.set_bind_group(1, &small_bg, &[]);
            for _ in 0..1000 {
                cp.dispatch_workgroups(16, 1, 1);
            }
        }
        let cb = enc.finish();
        let dt = t0.elapsed().as_nanos() as u64;
        drop(cb);
        if r > 0 {
            cpu_record_ns[r - 1] = dt;
        }
    }

    // 4. Parallel CPU recording (4 threads x 250 dispatches).
    let mut parallel_record_ns = [0u64; 10];
    for r in 0..11 {
        let t0 = Instant::now();
        let cbs: Vec<_> = thread::scope(|s| {
            let mut handles = Vec::with_capacity(4);
            for _ in 0..4 {
                handles.push(s.spawn(|| {
                    let mut enc = device.create_command_encoder(&Default::default());
                    {
                        let mut cp = enc.begin_compute_pass(&Default::default());
                        cp.set_pipeline(&pipeline);
                        cp.set_bind_group(1, &small_bg, &[]);
                        for _ in 0..250 {
                            cp.dispatch_workgroups(16, 1, 1);
                        }
                    }
                    enc.finish()
                }));
            }
            handles.into_iter().map(|h| h.join().unwrap()).collect()
        });
        let dt = t0.elapsed().as_nanos() as u64;
        drop(cbs);
        if r > 0 {
            parallel_record_ns[r - 1] = dt;
        }
    }

    // 5. Many small dispatches in single batch (500 dispatches in 1 submit + wait).
    let mut many_small_ns = [0u64; 10];
    for r in 0..11 {
        let t0 = Instant::now();
        let mut enc = device.create_command_encoder(&Default::default());
        {
            let mut cp = enc.begin_compute_pass(&Default::default());
            cp.set_pipeline(&pipeline);
            cp.set_bind_group(1, &small_bg, &[]);
            for _ in 0..500 {
                cp.dispatch_workgroups(16, 1, 1);
            }
        }
        queue.submit([enc.finish()]);
        device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
        let dt = t0.elapsed().as_nanos() as u64;
        if r == 0 {
            let mut cenc = device.create_command_encoder(&Default::default());
            cenc.copy_buffer_to_buffer(&small_buf, 0, &small_read, 0, 4096);
            queue.submit([cenc.finish()]);
            let slice = small_read.slice(..);
            slice.map_async(wgpu::MapMode::Read, |res| res.unwrap());
            device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
            {
                let data = slice.get_mapped_range().unwrap();
                for (i, w) in data.chunks_exact(4).enumerate() {
                    assert_eq!(u32::from_le_bytes(w.try_into().unwrap()), (i * i + 7) as u32);
                }
            }
            small_read.unmap();
        } else {
            many_small_ns[r - 1] = dt;
        }
    }

    // 6. Large batch compute (65,536 elements = 1024 workgroups x 64 threads).
    let mut large_batch_ns = [0u64; 10];
    for r in 0..11 {
        let t0 = Instant::now();
        let mut enc = device.create_command_encoder(&Default::default());
        {
            let mut cp = enc.begin_compute_pass(&Default::default());
            cp.set_pipeline(&pipeline);
            cp.set_bind_group(1, &large_bg, &[]);
            cp.dispatch_workgroups(1024, 1, 1);
        }
        queue.submit([enc.finish()]);
        device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
        let dt = t0.elapsed().as_nanos() as u64;
        if r == 0 {
            let mut cenc = device.create_command_encoder(&Default::default());
            cenc.copy_buffer_to_buffer(&large_buf, 0, &large_read, 0, large_size);
            queue.submit([cenc.finish()]);
            let slice = large_read.slice(..);
            slice.map_async(wgpu::MapMode::Read, |res| res.unwrap());
            device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
            {
                let data = slice.get_mapped_range().unwrap();
                for (i, w) in data.chunks_exact(4).enumerate() {
                    let expected = ((i as u64).wrapping_mul(i as u64).wrapping_add(7)) as u32;
                    assert_eq!(u32::from_le_bytes(w.try_into().unwrap()), expected);
                }
            }
            large_read.unmap();
        } else {
            large_batch_ns[r - 1] = dt;
        }
    }

    // 7. Readback latency (4,096 bytes GPU -> CPU).
    let mut readback_ns = [0u64; 10];
    for r in 0..11 {
        let t0 = Instant::now();
        let mut cenc = device.create_command_encoder(&Default::default());
        cenc.copy_buffer_to_buffer(&small_buf, 0, &small_read, 0, 4096);
        queue.submit([cenc.finish()]);
        let slice = small_read.slice(..);
        slice.map_async(wgpu::MapMode::Read, |res| res.unwrap());
        device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
        let last_word = {
            let data = slice.get_mapped_range().unwrap();
            u32::from_le_bytes(data[4092..4096].try_into().unwrap())
        };
        small_read.unmap();
        let dt = t0.elapsed().as_nanos() as u64;
        assert_eq!(last_word, 1023 * 1023 + 7);
        if r > 0 {
            readback_ns[r - 1] = dt;
        }
    }

    // 8. Texture streaming (256x256 RGBA8 = 262,144 bytes upload + wait).
    let tex_bytes: Vec<u8> = (0..(256 * 256 * 4))
        .map(|i| ((i as u32).wrapping_mul(31).wrapping_add(7)) as u8)
        .collect();
    let tex = device.create_texture(&wgpu::TextureDescriptor {
        label: None,
        size: wgpu::Extent3d {
            width: 256,
            height: 256,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba8Unorm,
        usage: wgpu::TextureUsages::COPY_DST | wgpu::TextureUsages::COPY_SRC,
        view_formats: &[],
        texture_binding_view_dimension: None,
    });
    let tex_read = device.create_buffer(&wgpu::BufferDescriptor {
        label: None,
        size: 256 * 256 * 4,
        usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let mut tex_stream_ns = [0u64; 10];
    for r in 0..11 {
        let t0 = Instant::now();
        queue.write_texture(
            tex.as_image_copy(),
            &tex_bytes,
            wgpu::TexelCopyBufferLayout {
                offset: 0,
                bytes_per_row: Some(256 * 4),
                rows_per_image: Some(256),
            },
            wgpu::Extent3d {
                width: 256,
                height: 256,
                depth_or_array_layers: 1,
            },
        );
        queue.submit([]);
        device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
        let dt = t0.elapsed().as_nanos() as u64;
        if r == 0 {
            let mut cenc = device.create_command_encoder(&Default::default());
            cenc.copy_texture_to_buffer(
                tex.as_image_copy(),
                wgpu::TexelCopyBufferInfo {
                    buffer: &tex_read,
                    layout: wgpu::TexelCopyBufferLayout {
                        offset: 0,
                        bytes_per_row: Some(256 * 4),
                        rows_per_image: Some(256),
                    },
                },
                wgpu::Extent3d {
                    width: 256,
                    height: 256,
                    depth_or_array_layers: 1,
                },
            );
            queue.submit([cenc.finish()]);
            let slice = tex_read.slice(..);
            slice.map_async(wgpu::MapMode::Read, |res| res.unwrap());
            device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
            {
                let data = slice.get_mapped_range().unwrap();
                assert_eq!(&*data, &tex_bytes[..]);
            }
            tex_read.unmap();
        } else {
            tex_stream_ns[r - 1] = dt;
        }
    }

    fn fmt_arr(arr: &[u64]) -> String {
        let parts: Vec<String> = arr.iter().map(|v| v.to_string()).collect();
        format!("[{}]", parts.join(","))
    }
    println!(
        "{{\"adapter\":{:?},\"startup_ns\":[{}],\"pipeline_create_ns\":{},\"cpu_record_1000_ns\":{},\"parallel_record_4x250_ns\":{},\"many_small_500_ns\":{},\"large_batch_64k_ns\":{},\"readback_4k_ns\":{},\"texture_stream_256_ns\":{}}}",
        adapter_name,
        startup_ns,
        fmt_arr(&pipeline_ns),
        fmt_arr(&cpu_record_ns),
        fmt_arr(&parallel_record_ns),
        fmt_arr(&many_small_ns),
        fmt_arr(&large_batch_ns),
        fmt_arr(&readback_ns),
        fmt_arr(&tex_stream_ns),
    );
}
