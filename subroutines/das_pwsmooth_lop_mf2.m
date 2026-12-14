function [ds] = das_pwsmooth_lop_mf2(dn,dip,ns,order,eps,type_mf)
% das_pwsmooth_lop_mf: structure-oriented median filtering (SOMF)



%enable_bp = true;   % true=开启带通，false=关闭
enable_bp = false; 
dt = 0.0005;        
f1 = 5; f2 = 10;    
f3 = 100; f4 = 150;  

[n1,n2]=size(dn);

if ns~=1  
    ns2=2*ns+1;
    [utmp] = str_pwspray_lop2d(dn,dip,ns,order,eps);
    u=reshape(utmp,n1,ns2,n2);
    
    for i2=1:n2
        if type_mf==0
            u(:,:,i2)= das_mf(u(:,:,i2),ns2,1,2);
        else
            u(:,:,i2)= das_svmf(u(:,:,i2),ns2,1,2);
        end
    end
    
    ds=squeeze(u(:,ns+1,:));
else
    ds=dn;
end

%% ===== 中值滤波后执行带通 =====
if enable_bp
    ds = trapezoid_filter_column(ds, dt, f1, f2, f3, f4);
end

return
end

%% 嵌套子函数：梯形带通滤波
function data_out = trapezoid_filter_column(data_in, dt, f1, f2, f3, f4)
    [nt, nx] = size(data_in);
    nfft = 2^nextpow2(nt); 
    
    fs = 1/dt;
    df = fs/nfft;
    freq = (0:nfft/2)*df;
    
    mask = zeros(size(freq));
    idx1 = find(freq >= f1 & freq < f2);
    if ~isempty(idx1)
        mask(idx1) = (freq(idx1) - f1) / (f2 - f1);
    end
    idx2 = find(freq >= f2 & freq <= f3);
    mask(idx2) = 1;
    idx3 = find(freq > f3 & freq <= f4);
    if ~isempty(idx3)
        mask(idx3) = (f4 - freq(idx3)) / (f4 - f3);
    end
    
    full_mask = [mask, fliplr(mask(2:end-1))];
    if length(full_mask) < nfft
        full_mask = [full_mask, zeros(1, nfft - length(full_mask))];
    else
        full_mask = full_mask(1:nfft);
    end
    full_mask = full_mask(:); 
    
    spec = fft(data_in, nfft, 1);
    data_out = real(ifft(spec .* full_mask, nfft, 1));
    data_out = data_out(1:nt, :);
end

