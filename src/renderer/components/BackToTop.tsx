import { useEffect, useRef, useState } from 'react';
import { FiArrowUp } from 'react-icons/fi';
import './BackToTop.css';

interface BackToTopProps {
  enabled: boolean;
}

// Floating button for every page that scrolls inside `.main-content`.
// It sits in a zero-height sticky anchor at the end of the scroll container,
// so it stays pinned to the bottom-right corner of the visible area.
const BackToTop = ({ enabled }: BackToTopProps) => {
  const anchorRef = useRef<HTMLDivElement>(null);
  const [visible, setVisible] = useState(false);

  useEffect(() => {
    const container = anchorRef.current?.closest<HTMLElement>('.main-content');
    if (!container || !enabled) {
      setVisible(false);
      return;
    }

    const update = () => {
      setVisible(container.scrollTop >= container.clientHeight);
    };

    update();
    container.addEventListener('scroll', update, { passive: true });
    window.addEventListener('resize', update);
    return () => {
      container.removeEventListener('scroll', update);
      window.removeEventListener('resize', update);
    };
  }, [enabled]);

  const handleClick = () => {
    anchorRef.current?.closest<HTMLElement>('.main-content')?.scrollTo({ top: 0, behavior: 'smooth' });
  };

  return (
    <div className="back-to-top-anchor" ref={anchorRef}>
      {/* Stays mounted so CSS can fade it in and out. */}
      <button
        type="button"
        className={`back-to-top${visible ? ' is-visible' : ''}`}
        onClick={handleClick}
        aria-label="Back to top"
        aria-hidden={!visible}
        tabIndex={visible ? 0 : -1}
      >
        <span>Back to Top</span>
        <FiArrowUp />
      </button>
    </div>
  );
};

export default BackToTop;
